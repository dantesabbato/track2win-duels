# Управляет жизненным циклом дуэлей между командами, включая создание, обработку и завершение,
# на основе рейтингов, расписаний и настроек компании
module DuelService
  extend self

  EXCLUDED_TEAM_UIDS = ['Менеджер по продажам', 'Премиальный менеджер'].freeze

  def check
    Company.active.find_each do |company|
      company.inside do
        process_scheduled_duels
        Rating.where(use_duel: true).find_each do |rating|
          expire_duels(rating)
          create_duels(rating)
        end
      end
    end
  rescue StandardError => e
    Rails.logger.error("Ошибка в DuelService#check: #{e.message}")
    raise
  end

  def create_duels(rating, time = Time.current)
    return unless rating.data_ready?(base_time_for(rating, time))
    eligible_teams = fetch_eligible_teams(rating, time)
    create_duel_pairs(eligible_teams, rating, time)
  rescue StandardError => e
    Rails.logger.error("Ошибка в DuelService#create_duels для рейтинга #{rating.id}: #{e.message}")
    raise
  end

  def create_duel_by_schedule(duel_schedule)
    duel_schedule.transaction do
      duel = Duel.create!(
        team1_id: duel_schedule.team1_id,
        team2_id: duel_schedule.team2_id,
        started_at: duel_schedule.started_at,
        ended_at: duel_schedule.started_at + duel_schedule.days.days,
        duel_schedule: duel_schedule,
        duel_machine: duel_schedule.duel_machine,
        company: duel_schedule.company,
        status: :pending
      )
      duel_schedule.update!(started: true)
      duel
    end
  rescue ActiveRecord::RecordInvalid => e
    Rails.logger.error("Ошибка в DuelService#create_duel_by_schedule для расписания #{duel_schedule.id}: #{e.message}")
    nil
  end

  def prev_duel(duel, team)
    Duel.for_team(team.id).where('started_at < ?', duel.started_at).order(started_at: :desc).first
  end

  def next_duel(duel, team)
    Duel.for_team(team.id).where('started_at > ? AND started_at < ?', duel.started_at, Time.current).order(:started_at).first
  end

  def expire_duels(rating)
    Duel.where(rating_id: rating.id).pending.includes(:duel_schedule).find_each do |duel|
      process_duel!(duel) if duel.data_ready?
    end
  end

  def expire_by_schedule(duel_schedule)
    duel = duel_schedule.duel
    process_duel!(duel) if duel&.data_ready?
  end

  # обрабатывает дуэль, определяет исход победа/ничья и обновляет награды
  def process_duel!(duel)
    points1 = points_for(duel, duel.team1_id)
    points2 = points_for(duel, duel.team2_id)

    return unless duel_ended?(duel, points1, points2)

    duel_ended_at = [Time.current, duel.ended_at].min
    duel.transaction do
      duel.update!(finished_at: Time.current, status: :done)
      duel.duel_schedule&.update!(finished: true)
      remove_hits(duel, duel_ended_at) if duel.use_seabattle? && duel.duel_machine.remove_hits?
      points1 == points2 ? process_draw!(duel, duel_ended_at) : process_winner!(duel, points1 > points2 ? duel.team1 : duel.team2, duel_ended_at)
    end
  rescue StandardError => e
    Rails.logger.error("Ошибка в DuelService#process_duel! для дуэли #{duel.id}: #{e.message}")
    raise
  end

  def duel_for(user, time = Time.current, rating = nil)
    duels = user_team_duels(user, time)
    rating ? duels.where(rating_id: rating.id).first : duels.first
  end

  def duels_for_user(user, time = Time.current)
    ratings = Rating.where(id: user.available_rating_ids(time)).where(use_duel: true)
    user_team_duels(user, time).where(rating_id: ratings.pluck(:id) + [nil])
  end

  def points_for(duel, team_id)
    if duel.use_seabattle?
      battle_field = Rusfinance::BattleField.where(team_id: team_id, duel_id: duel.id).last
      Rusfinance::PutShip.where(battle_field: battle_field).where.not(state: 2).count
    else
      leaderboards = PlayerRatingService.rating_leaderboards(duel.company, duel.rating, duel.ended_at)
      leaderboards.sum do |leaderboard|
        team_row = leaderboard.cached_rows.find { |row| row.team.id == team_id }
        team_row ? team_row.summary * Team.find(duel.other_team_id(team_id)).users.count : 0
      end
    end
  rescue StandardError => e
    Rails.logger.error("Ошибка в DuelService#points_for для дуэли #{duel.id}, команды #{team_id}: #{e.message}")
    0
  end

  def user_points(duel, user)
    player = duel.player_setting.players.where(user: user).by_date(duel.ended_at).first
    player ? player.summary + player.ability_summary : 0
  rescue StandardError => e
    Rails.logger.error("Ошибка в DuelService#user_points для дуэли #{duel.id}, пользователя #{user.id}: #{e.message}")
    0
  end

  private

  def process_scheduled_duels
    check_expire_duels_by_schedule
    check_start_duels_by_schedule
  end

  def check_expire_duels_by_schedule
    DuelSchedule.where(started: true, finished: false).includes(:duel).find_each do |duel_schedule|
      expire_by_schedule(duel_schedule)
    end
  end

  def check_start_duels_by_schedule
    DuelSchedule.where(started: false).includes(:company, :team1, :team2).find_each do |duel_schedule|
      create_duel_by_schedule(duel_schedule)
    end
  end

  def base_time_for(rating, time)
    rating.period_for_date(time).first - 1.hour
  end

  def fetch_eligible_teams(rating, time)
    leaderboard = PlayerRatingService.rating_leaderboards(rating.company, rating, time).first
    return [] unless leaderboard

    teams = leaderboard.cached_rows.map(&:team)
    # не создаём новые дуэли, если уже есть созданные в этом интервале для этих команд
used_team_ids = Duel.active_for(time)
                    .where(team1_id: teams.map(&:id))
                    .or(Duel.where(team2_id: teams.map(&:id)))
                    .distinct
                    .pluck('UNION ALL SELECT team1_id FROM duels UNION ALL SELECT team2_id FROM duels')
    # не создавать дуэли для ГПБ, если это ПМ или МП
    excluded_teams = Team.where(uid: EXCLUDED_TEAM_UIDS)
    teams.select { |team| !used_team_ids.include?(team.id) && !excluded_teams.include?(team) }.shuffle
  end

  def create_duel_pairs(teams, rating, time)
    teams.pop unless teams.count.even?
    teams.each_slice(2) do |team1, team2|
      Duel.create!(
        team1: team1,
        team2: team2,
        started_at: rating.period_for_date(time).first,
        ended_at: rating.period_for_date(time).last,
        rating_id: rating.id,
        duel_machine: duel_machine(rating, time),
        company: rating.company,
        status: :pending
      )
    end
  end

  def user_team_duels(user, time)
    team_ids = user.history_teams.in_time(time).pluck(:id)
    return Duel.none if team_ids.empty?
    Duel.active_for(time).where('team1_id IN (:team_ids) OR team2_id IN (:team_ids)', team_ids: team_ids)
  end

  def process_draw!(duel, time)
    return unless (draw_award = duel.draw_award)

    users_for(duel, [duel.team1_id, duel.team2_id], time).each do |user|
      award_user!(user, draw_award, time)
    end
    DuelEvent.create_by_event!(duel, nil, :team_draw, team1: duel.team1.name, team2: duel.team2.name)
  end

  def process_winner!(duel, winner_team, time)
    duel.update!(winner_id: winner_team.id)
    return unless (winner_award = duel.winner_award)

    users_for(duel, winner_team.id, time).each do |user|
      award_user!(user, winner_award, time)
    end

    if duel.use_seabattle?
      notify_seabattle_results(duel, winner_team, time)
    end

    loser_team = Team.find(duel.other_team_id(winner_team.id))
    DuelEvent.create_by_event!(duel, nil, :team_win, team: winner_team.name)
    DuelEvent.create_by_event!(duel, nil, :team_lost, team: loser_team.name)
  end

  def award_user!(user, award, time)
    new_level = next_level(user, award, time)
    awarding = Awarding.create_for!(user, time, award_level: new_level)
    user.award_level_achieves.create(award_level: new_level, created_at: time) if award.award_levels.count > 1
  end

  def notify_seabattle_results(duel, winner_team, time)
    loser_team = Team.find(duel.other_team_id(winner_team.id))
    our_service = Rusfinance::BattleService.new(duel: duel, team: winner_team)
    enemy_service = Rusfinance::BattleService.new(duel: duel, team: loser_team)
    
    our_hitters = users_for(duel, winner_team.id, time).map { |user| our_service.bit_dead_ships_counts(user) }
    enemy_hitters = users_for(duel, loser_team.id, time).map { |user| enemy_service.bit_dead_ships_counts(user) }

    WebsocketService.perform(
      user_ids: users_for(duel, [winner_team.id, loser_team.id], time).pluck(:id),
      type: 'FINISH_DUEL',
      info: { winner_id: winner_team.id, hitters: our_hitters + enemy_hitters }
    )
  end

  def remove_hits(duel, time)
    yadra = duel.duel_machine.shoot_action&.points_resource
    return unless yadra

    users_for(duel, [duel.team1_id, duel.team2_id], time).find_each do |user|
      hits_count = user.user_summaries.find_by(points_resource: yadra)&.value.to_i
      next unless hits_count.positive?

      change = user.points_resource_changes.create!(points_resource: yadra, points: -hits_count)
      change.correct_user_points!(1)
      user.awardings.where(taken: false)
          .joins(:award_level_resources)
          .where(award_level_resources: { points_resource: yadra })
          .destroy_all
    end
  end

  def next_level(user, award, time)
    current_achieve = user.award_level_achieves
                          .where(created_at: award.period(time), award_level_id: award.award_levels.pluck(:id))
                          .order(:award_level_id)
                          .last
    award.award_levels.where('id > ?', current_achieve&.award_level_id || 0)
         .order(:id).first || award.award_levels.first
  end

  def users_for(duel, team_ids, time)
    active_users(duel, time).includes(:memberships)
                            .where(memberships: { team_id: team_ids })
                            .where('memberships.dates @> ?', time.to_date)
  end

  def active_users(duel, time)
    users = User.all
    users = users.in_same_groups(duel.rating.group_ids, time: time) if duel.rating&.for_group?
    users
  end

  def duel_machine(rating, time)
    if rating&.for_group?
      user = User.in_same_groups(rating.group_ids, time: time).sample
      rating.company.duel_machine(user)
    else
      rating.company.duel_machines.first
    end
  end

  def duel_ended?(duel, points1, points2)
    (duel.use_seabattle? && (points1.zero? || points2.zero?)) || (duel.expired? && duel.data_ready?)
  end
end
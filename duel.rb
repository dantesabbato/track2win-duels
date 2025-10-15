# Представляет дуэль между двумя командами, управляя статусами, наградами и событиями
class Duel < ActiveRecord::Base
  include Models::Companiable

  enum status: { pending: 'pending', done: 'done' }

  belongs_to :rating
  belongs_to :team1, class_name: 'Team', foreign_key: 'team1_id'
  belongs_to :team2, class_name: 'Team', foreign_key: 'team2_id'
  belongs_to :winner, class_name: 'Team', foreign_key: 'winner_id'
  belongs_to :duel_schedule
  belongs_to :duel_machine
  belongs_to :company
  has_many :duel_events, dependent: :destroy

  validates :company, :team1, :team2, :status, presence: true
  validate :check_existing_duel, on: :create

  scope :pending, -> { where(status: :pending) }
  scope :done, -> { where(status: :done) }
  scope :finished, -> { where.not(finished_at: nil) }
  scope :active_for, ->(time) { where('started_at <= ? AND ended_at >= ?', time, time) }
  scope :for_team, ->(team_id) { where('team1_id = :team_id OR team2_id = :team_id', team_id: team_id) }
  scope :for_teams, ->(team_ids) { where('team1_id IN (:team_ids) OR team2_id IN (:team_ids)', team_ids: team_ids) }

  after_create :init_battle_fields, if: :use_seabattle?
  after_create :log_start_event

  def draw_award
    rating&.draw_award || duel_machine&.draw_award
  end

  def winner_award
    rating&.winner_award || duel_machine&.winner_award
  end

  def player_setting
    rating&.player_setting || duel_machine&.player_setting
  end

  def use_seabattle?
    duel_machine&.use_seabattle?
  end

  def expired?
    ended_at <= Time.current
  end

  def finished?
    finished_at.present?
  end

  def data_ready?
    rating ? rating.data_ready?(ended_at) : duel_schedule&.data_ready?
  end

  def other_team_id(team_id)
    return team2_id if team1_id == team_id
    return team1_id if team2_id == team_id
    nil
  end

  def achieve_number_for(user)
    return 0 unless winner_award

    current_achieve = 
      user.award_level_achieves
          .where(created_at: winner_award.period(started_at), award_level_id: winner_award.award_levels.pluck(:id))
          .order(:award_level_id)
          .last
    current_achieve&.award_level&.num || 0
  end

  def user_ids
    (team1.user_ids + team2.user_ids).uniq
  end

  private

  def init_battle_fields
    Rusfinance::BattleService.new(team: team1, enemy_team: team2, duel: self)
    Rusfinance::BattleService.new(team: team2, enemy_team: team1, duel: self)
  end

  def log_start_event
    put_time = started_at + duel_machine.put_ship_days.to_i.days
    DuelEvent.create_by_event!(self, nil, :duel_start, team1: team1.name, team2: team2.name, end_date: put_time.strftime('%d.%m.%Y'))
  end

  def check_existing_duel
    if Duel.for_teams([team1_id, team2_id])
           .where('started_at <= ? AND ended_at >= ?', ended_at, started_at)
           .exists?
      errors.add(:started_at, 'is conflicting period')
    end
  end
end
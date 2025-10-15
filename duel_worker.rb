require 'sidekiq-scheduler'

# Выполняет периодическую обработку дуэлей, включая создание, завершение и механику боя
class DuelWorker
  include Sidekiq::Worker

  sidekiq_options retry: false, queue: :duels

  def perform
    Rails.logger.info("Запуск DuelWorker в #{Time.current}")
    Chewy.strategy(:sidekiq) do
      Company.active.find_each do |company|
        company.inside do
          process_scheduled_duels
          process_rating_duels
          process_seabattle_duels(company) if company.use_duel_machine?
        end
      end
    end
    Rails.logger.info("Завершение DuelWorker в #{Time.current}")
  rescue StandardError => e
    Rails.logger.error("Ошибка в DuelWorker#perform: #{e.message}")
    raise
  end

  private

  def process_scheduled_duels
    check_expire_duels_by_schedule
    check_start_duels_by_schedule
  end

  def process_rating_duels
    Rating.where(use_duel: true).find_each do |rating|
      DuelService.expire_duels(rating)
      DuelService.create_duels(rating)
    end
  end

  def process_seabattle_duels(company)
    company.duel_machines.where(use_seabattle: true).find_each do |duel_machine|
      Duel.pending
          .where(duel_machine: duel_machine)
          .includes(:team1, :team2)
          .find_each do |duel|
        next unless fight_start_time?(duel, duel_machine)

        [duel.team1, duel.team2].each do |team|
          Rusfinance::BattleService.new(team: team, duel: duel).auto_put_ships
        end
        DuelEvent.create_by_event!(duel, nil, :fight_start)
      end
    end
  end

  def fight_start_time?(duel, duel_machine)
    Time.current.beginning_of_hour == (duel.started_at + duel_machine.put_ship_days.days).beginning_of_hour
  end

  def check_expire_duels_by_schedule
    DuelSchedule.where(started: true, finished: false).includes(:duel).find_each do |duel_schedule|
      DuelService.expire_by_schedule(duel_schedule)
    end
  end

  def check_start_duels_by_schedule
    DuelSchedule.where(started: false).includes(:company, :team1, :team2).find_each do |duel_schedule|
      DuelService.create_duel_by_schedule(duel_schedule)
    end
  end
end
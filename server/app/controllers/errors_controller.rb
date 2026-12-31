class ErrorsController < ApplicationController
  before_action :load_app

  def index
    @mine = params[:assigned] == "me"
    @groups = metrics.error_groups(assignee: (current_user if @mine))
    @series = metrics.error_series
    @summary = metrics.summary(metrics.app_scope)
  end

  def show
    @group = find_group
    @users = User.order(:email)
    @series = metrics.error_series(fingerprint: @group.fingerprint)
    @by_tx = ErrorRollup.where(app_id: current_app.id, fingerprint: @group.fingerprint, ts: metrics.from..metrics.to)
                        .group(:tx_type, :tx_name).order(Arel.sql("sum(count) DESC")).pluck(:tx_type, :tx_name, Arel.sql("sum(count)"))
    @traces = Trace.where(app_id: current_app.id, error_class: @group.error_class, tx_name: @by_tx.map { |r| r[1] })
                   .where(ts: metrics.from..metrics.to).order(ts: :desc).limit(10)
    @events = events_of(@group).order(ts: :desc, id: :desc).limit(20)
  end

  # One occurrence, with its neighbours in the group. Events can share a
  # timestamp, so the row id breaks ties.
  def event
    @group = find_group
    events = events_of(@group)
    @event = events.find_by!(event_id: params[:event_id])
    @older = events.where("(ts, id) < (?, ?)", @event.ts, @event.id).order(ts: :desc, id: :desc).first
    @newer = events.where("(ts, id) > (?, ?)", @event.ts, @event.id).order(ts: :asc, id: :asc).first
  end

  # A blank assignee_id unassigns.
  def assign
    group = find_group
    id = params.fetch(:assignee_id)
    assignee = User.find_by(id: id) if id.present?
    back = app_error_path(current_app, group.fingerprint, **range_params)
    return redirect_to(back, alert: "That user no longer exists.") if id.present? && !assignee

    group.update!(assignee: assignee)
    redirect_to back, notice: assignee ? "Assigned to #{assignee.display_name}." : "Unassigned."
  end

  private

  def find_group
    ErrorGroup.find_by!(app_id: current_app.id, fingerprint: params[:fingerprint])
  end

  def events_of(group)
    ErrorEvent.where(app_id: current_app.id, fingerprint: group.fingerprint)
  end
end

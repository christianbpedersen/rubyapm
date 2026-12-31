class ErrorsController < ApplicationController
  before_action :load_app

  before_action :load_group, only: %i[show event status assign]

  def index
    @status = ErrorGroup::STATUSES.include?(params[:status]) ? params[:status] : "unresolved"
    @mine = params[:assigned] == "me"
    @groups = metrics.error_groups(status: @status, assignee: (current_user if @mine))
    @series = metrics.error_series
    @summary = metrics.summary(metrics.app_scope)
  end

  def show
    @status_changes = @group.status_changes.order(created_at: :desc, id: :desc)
    @users = User.order(:email)
    @series = metrics.error_series(fingerprint: @group.fingerprint)
    rollups = ErrorRollup.where(app_id: current_app.id, fingerprint: @group.fingerprint)
    @by_tx = rollups.where(ts: metrics.from..metrics.to)
                    .group(:tx_type, :tx_name).order(Arel.sql("sum(count) DESC")).pluck(:tx_type, :tx_name, Arel.sql("sum(count)"))
    # A from/to window reaching past now has no chart bar for the bin still
    # filling, so count its rows: "Show that time" can lead to just that bin.
    @in_window = metrics.range ? @series.sum : @by_tx.sum { |r| r[2].to_i }
    @traces = Trace.where(app_id: current_app.id, error_class: @group.error_class, tx_name: @by_tx.map { |r| r[1] })
                   .where(ts: metrics.from..metrics.to).order(ts: :desc).limit(10)
    @last_window = window_around(rollups.maximum(:ts)) if @by_tx.empty?
    @events = events_of(@group).order(ts: :desc, id: :desc).limit(20)
  end

  # One occurrence, with its neighbours in the group. Events can share a
  # timestamp, so the row id breaks ties.
  def event
    events = events_of(@group)
    @event = events.find_by!(event_id: params[:event_id])
    @older = events.where("(ts, id) < (?, ?)", @event.ts, @event.id).order(ts: :desc, id: :desc).first
    @newer = events.where("(ts, id) > (?, ?)", @event.ts, @event.id).order(ts: :asc, id: :asc).first
    @trace = trace_of(@event)
  end

  def status
    return head :unprocessable_entity unless ErrorGroup::STATUSES.include?(params[:to])

    @group.change_status!(params[:to], by: current_user)
    redirect_to app_error_path(current_app, @group.fingerprint, **range_params), status: :see_other
  end

  # A blank assignee_id unassigns.
  def assign
    id = params.fetch(:assignee_id)
    assignee = User.find_by(id: id) if id.present?
    back = app_error_path(current_app, @group.fingerprint, **range_params)
    return redirect_to(back, alert: "That user no longer exists.") if id.present? && !assignee

    @group.update!(assignee: assignee)
    redirect_to back, notice: assignee ? "Assigned to #{assignee.display_name}." : "Unassigned."
  end

  private

  # An hour either side: compaction moves a row back to the start of its hour,
  # up to 59 minutes before the traces it counted. Nil when nothing is stored.
  def window_around(time)
    { from: (time - 1.hour).to_i, to: (time + 1.hour).to_i } if time
  end

  def load_group
    @group = ErrorGroup.find_by!(app_id: current_app.id, fingerprint: params[:fingerprint])
  end

  # The stored trace of the request the event happened in, if there is one. A
  # nil id must not match the traces older agents sent without one.
  def trace_of(event)
    id = Trace.normalize_transaction_id(event.data["transaction_id"])
    Trace.where(app_id: current_app.id, transaction_id: id).pick(:id) if id
  end

  def events_of(group)
    ErrorEvent.where(app_id: current_app.id, fingerprint: group.fingerprint)
  end
end

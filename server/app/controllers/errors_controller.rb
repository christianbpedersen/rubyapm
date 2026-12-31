class ErrorsController < ApplicationController
  before_action :load_app

  before_action :load_group, only: %i[show status assign]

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
    # The lowest rate below 1 among the window's events; nil if none was sampled.
    # jsonpath skips events with no rate (older agents) or a non-numeric one.
    @sample_rate = ErrorEvent.where(app_id: current_app.id, fingerprint: @group.fingerprint, ts: metrics.from..metrics.to)
                             .where("jsonb_path_exists(data, '$.sample_rate ? (@ < 1)')")
                             .minimum(Arel.sql("(data->>'sample_rate')::numeric"))
    @by_tx = ErrorRollup.where(app_id: current_app.id, fingerprint: @group.fingerprint, ts: metrics.from..metrics.to)
                        .group(:tx_type, :tx_name).order(Arel.sql("sum(count) DESC")).pluck(:tx_type, :tx_name, Arel.sql("sum(count)"))
    @traces = Trace.where(app_id: current_app.id, error_class: @group.error_class, tx_name: @by_tx.map { |r| r[1] })
                   .where(ts: metrics.from..metrics.to).order(ts: :desc).limit(10)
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

  def load_group
    @group = ErrorGroup.find_by!(app_id: current_app.id, fingerprint: params[:fingerprint])
  end
end

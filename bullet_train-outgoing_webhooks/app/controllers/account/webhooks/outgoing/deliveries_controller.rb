class Account::Webhooks::Outgoing::DeliveriesController < Account::ApplicationController
  account_load_and_authorize_resource :delivery, through: :endpoint, through_association: :deliveries
  before_action :load_redelivery_endpoint, only: %i[new_redelivery redeliver_range]

  # GET /account/webhooks/outgoing/endpoints/:endpoint_id/deliveries
  # GET /account/webhooks/outgoing/endpoints/:endpoint_id/deliveries.json
  def index
    # if you only want these objects shown on their parent's show page, uncomment this:
    redirect_to [:account, @endpoint]
  end

  # GET /account/webhooks/outgoing/deliveries/:id
  # GET /account/webhooks/outgoing/deliveries/:id.json
  def show
    @delivery.delivery_attempts.load
  end

  # GET /account/webhooks/outgoing/endpoints/:endpoint_id/deliveries/new
  def new
  end

  # GET /account/webhooks/outgoing/deliveries/:id/edit
  def edit
  end

  # POST /account/webhooks/outgoing/endpoints/:endpoint_id/deliveries
  # POST /account/webhooks/outgoing/endpoints/:endpoint_id/deliveries.json
  def create
    respond_to do |format|
      if @delivery.save
        format.html { redirect_to [:account, @endpoint, :deliveries], notice: I18n.t("webhooks/outgoing/deliveries.notifications.created") }
        format.json { render :show, status: :created, location: [:account, @delivery] }
      else
        format.html { render :new, status: :unprocessable_entity }
        format.json { render json: @delivery.errors, status: :unprocessable_entity }
      end
    end
  end

  # PATCH/PUT /account/webhooks/outgoing/deliveries/:id
  # PATCH/PUT /account/webhooks/outgoing/deliveries/:id.json
  def update
    respond_to do |format|
      if @delivery.update(delivery_params)
        format.html { redirect_to [:account, @delivery], notice: I18n.t("webhooks/outgoing/deliveries.notifications.updated") }
        format.json { render :show, status: :ok, location: [:account, @delivery] }
      else
        format.html { render :edit, status: :unprocessable_entity }
        format.json { render json: @delivery.errors, status: :unprocessable_entity }
      end
    end
  end

  # DELETE /account/webhooks/outgoing/deliveries/:id
  # DELETE /account/webhooks/outgoing/deliveries/:id.json
  def destroy
    @delivery.destroy
    respond_to do |format|
      format.html { redirect_to [:account, @endpoint, :deliveries], notice: I18n.t("webhooks/outgoing/deliveries.notifications.destroyed") }
      format.json { head :no_content }
    end
  end

  # POST /account/webhooks/outgoing/deliveries/:id/redeliver
  # POST /account/webhooks/outgoing/deliveries/:id/redeliver.json
  # Redelivering sends traffic to the receiver, so it needs permission to update the endpoint, not just to read the
  # delivery.
  def redeliver
    @delivery = Webhooks::Outgoing::Delivery.accessible_by(current_ability).find(params[:id])
    @endpoint = @delivery.endpoint
    authorize! :update, @endpoint

    # The form sends the attempt count it was rendered with, so a double-click or a stale page sends at most once.
    # A count that isn't a number is treated like a stale page.
    expected_attempt_count = Integer(params.require(:attempt_count).to_s, 10, exception: false)
    result = @delivery.redeliver(expected_attempt_count: expected_attempt_count)

    respond_to do |format|
      format.html do
        flash_type = (result == :queued) ? :notice : :alert
        redirect_to [:account, @delivery], flash_type => I18n.t("webhooks/outgoing/deliveries.notifications.redelivery.#{result}")
      end
      format.json { render json: {result: result}, status: (result == :queued) ? :accepted : :conflict }
    end
  end

  # GET /account/webhooks/outgoing/endpoints/:endpoint_id/deliveries/redeliver_range
  def new_redelivery
    @range = Webhooks::Outgoing::RedeliveryRange.new(time_zone: @time_zone)
  end

  # POST /account/webhooks/outgoing/endpoints/:endpoint_id/deliveries/redeliver_range
  def redeliver_range
    @range = Webhooks::Outgoing::RedeliveryRange.new(time_zone: @time_zone,
      from: params[:from], to: params[:to], include_delivered: params[:include_delivered])
    if @range.valid?
      @endpoint.redeliver_events(from: @range.from, to: @range.to, include_delivered: @range.include_delivered, requested_by: current_user)
      respond_to do |format|
        format.html { redirect_to [:account, @endpoint], notice: I18n.t("webhooks/outgoing/deliveries.notifications.redelivery.range_queued") }
        format.json { render json: {result: :queued}, status: :accepted }
      end
    else
      respond_to do |format|
        format.html { render :new_redelivery, status: :unprocessable_entity }
        format.json { render json: {result: :invalid_range}, status: :unprocessable_entity }
      end
    end
  end

  private

  def load_redelivery_endpoint
    @endpoint = Webhooks::Outgoing::Endpoint.accessible_by(current_ability).find(params[:endpoint_id])
    authorize! :update, @endpoint
    authorize! :read, Webhooks::Outgoing::Delivery
    @team = @endpoint.try(:team)
    @time_zone = @team&.time_zone || current_user.time_zone || Time.zone.name

    if @endpoint.deactivated?
      respond_to do |format|
        format.html { redirect_to [:account, @endpoint], alert: I18n.t("webhooks/outgoing/deliveries.notifications.redelivery.endpoint_deactivated") }
        format.json { render json: {result: :endpoint_deactivated}, status: :unprocessable_entity }
      end
    end
  end

  # Never trust parameters from the scary internet, only allow the white list through.
  def delivery_params
    strong_params = params.require(:webhooks_outgoing_delivery).permit(
      :event_id,
      :endpoint_url,
      :delivered_at,
      # 🚅 super scaffolding will insert new fields above this line.
      # 🚅 super scaffolding will insert new arrays above this line.
    )

    # 🚅 super scaffolding will insert processing for new fields above this line.

    strong_params
  end
end

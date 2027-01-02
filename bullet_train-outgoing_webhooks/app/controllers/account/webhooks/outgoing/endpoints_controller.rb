class Account::Webhooks::Outgoing::EndpointsController < Account::ApplicationController
  account_load_and_authorize_resource :endpoint,
    through: BulletTrain::OutgoingWebhooks.parent_association,
    through_association: :webhooks_outgoing_endpoints,
    member_actions: [:activate, :deactivate, :rotate_secret, :rollback_secret, :revoke_previous_secret]
  before_action { @parent = instance_variable_get("@#{BulletTrain::OutgoingWebhooks.parent_association}") }

  # GET /account/teams/:team_id/webhooks/outgoing/endpoints
  # GET /account/teams/:team_id/webhooks/outgoing/endpoints.json
  def index
    # if you only want these objects shown on their parent's show page, uncomment this:
    # redirect_to [:account, @team]
  end

  # GET /account/webhooks/outgoing/endpoints/:id
  # GET /account/webhooks/outgoing/endpoints/:id.json
  def show
    # The secret is shown in full only on the first page view after the endpoint was created or its secret rotated.
    # The session holds the endpoint ID, never the secret.
    just_revealed = session[:revealed_webhook_secret_endpoint_id] == @endpoint.id && can?(:rotate_secret, @endpoint)
    if just_revealed
      session.delete(:revealed_webhook_secret_endpoint_id)
      response.headers["Cache-Control"] = "no-store"
    end
    @webhook_secret_visibility = @endpoint.webhook_secret_visibility(can_manage: can?(:rotate_secret, @endpoint), just_revealed: just_revealed)
    @deliveries = @endpoint.deliveries.with_attempt_count.includes(:event)
  end

  # GET /account/teams/:team_id/webhooks/outgoing/endpoints/new
  def new
  end

  # GET /account/webhooks/outgoing/endpoints/:id/edit
  def edit
  end

  # POST /account/teams/:team_id/webhooks/outgoing/endpoints
  # POST /account/teams/:team_id/webhooks/outgoing/endpoints.json
  def create
    respond_to do |format|
      if @endpoint.save
        # Go to the endpoint page, where the new secret is shown this one time.
        reveal_webhook_secret_once(@endpoint) if request.format.html?
        format.html { redirect_to [:account, @endpoint], notice: I18n.t("webhooks/outgoing/endpoints.notifications.created") }
        format.json { render :show, status: :created, location: [:account, @endpoint] }
      else
        format.html { render :new, status: :unprocessable_entity }
        format.json { render json: @endpoint.errors, status: :unprocessable_entity }
      end
    end
  end

  # PATCH/PUT /account/webhooks/outgoing/endpoints/:id
  # PATCH/PUT /account/webhooks/outgoing/endpoints/:id.json
  def update
    respond_to do |format|
      if @endpoint.update(endpoint_params)
        format.html { redirect_to [:account, @endpoint], notice: I18n.t("webhooks/outgoing/endpoints.notifications.updated") }
        format.json { render :show, status: :ok, location: [:account, @endpoint] }
      else
        format.html { render :edit, status: :unprocessable_entity }
        format.json { render json: @endpoint.errors, status: :unprocessable_entity }
      end
    end
  end

  # DELETE /account/webhooks/outgoing/endpoints/:id
  # DELETE /account/webhooks/outgoing/endpoints/:id.json
  def destroy
    @endpoint.destroy
    respond_to do |format|
      format.html { redirect_to [:account, @parent, :webhooks_outgoing_endpoints], notice: I18n.t("webhooks/outgoing/endpoints.notifications.destroyed") }
      format.json { head :no_content }
    end
  end

  # POST /account/webhooks/outgoing/endpoints/:id/ping
  def ping
    @endpoint = Webhooks::Outgoing::Endpoint.find(params[:id])
    authorize! :update, @endpoint
    if @endpoint.ping
      redirect_to [:account, @endpoint], notice: I18n.t("webhooks/outgoing/endpoints.notifications.ping_queued")
    else
      redirect_to [:account, @endpoint], alert: I18n.t("webhooks/outgoing/endpoints.notifications.ping_deactivated")
    end
  end

  # POST /account/webhooks/outgoing/endpoints/:id/rotate_secret
  # `account_load_and_authorize_resource` loads the endpoint and authorizes `:rotate_secret`, which `manage` includes.
  # Pass `revoke_previous=1` to stop signing with the old secret immediately (e.g. after a leak).
  def rotate_secret
    overlap = params[:revoke_previous].present? ? 0 : Rails.configuration.outgoing_webhooks[:webhook_secret_rotation_overlap]
    @endpoint.rotate_webhook_secret!(overlap: overlap, rotated_by: current_user)
    reveal_webhook_secret_once(@endpoint)

    respond_to do |format|
      format.html { redirect_to [:account, @endpoint], notice: I18n.t("webhooks/outgoing/endpoints.notifications.secret_rotated") }
    end
  end

  # POST /account/webhooks/outgoing/endpoints/:id/rollback_secret
  def rollback_secret
    rolled_back = @endpoint.rollback_webhook_secret!(rotated_by: current_user)
    reveal_webhook_secret_once(@endpoint) if rolled_back

    respond_to do |format|
      if rolled_back
        format.html { redirect_to [:account, @endpoint], notice: I18n.t("webhooks/outgoing/endpoints.notifications.secret_rolled_back") }
      else
        format.html { redirect_to [:account, @endpoint], alert: I18n.t("webhooks/outgoing/endpoints.notifications.secret_rollback_unavailable") }
      end
    end
  end

  # POST /account/webhooks/outgoing/endpoints/:id/revoke_previous_secret
  def revoke_previous_secret
    @endpoint.revoke_previous_webhook_secret!(rotated_by: current_user)

    respond_to do |format|
      format.html { redirect_to [:account, @endpoint], notice: I18n.t("webhooks/outgoing/endpoints.notifications.previous_secret_revoked") }
    end
  end

  # One-way upgrade of a legacy endpoint to the current signature method. Authorized like editing the endpoint
  # (`can?(:edit, endpoint)`), so it's loaded and authorized here rather than as a member action, which would need
  # `manage`. There is deliberately no action that goes back to legacy.
  # POST /account/webhooks/outgoing/endpoints/:id/upgrade_signature
  def upgrade_signature
    @endpoint = Webhooks::Outgoing::Endpoint.find(params[:id])
    authorize! :edit, @endpoint
    upgraded = @endpoint.upgrade_signature!(upgraded_by: current_user)

    respond_to do |format|
      if upgraded
        format.html { redirect_to [:account, @endpoint], notice: I18n.t("webhooks/outgoing/endpoints.notifications.signature_upgraded") }
      else
        format.html { redirect_to [:account, @endpoint], alert: I18n.t("webhooks/outgoing/endpoints.notifications.signature_already_current") }
      end
    end
  end

  # POST /account/webhooks/outgoing/endpoints/:id/activate
  def activate
    respond_to do |format|
      if @endpoint.reactivate!
        format.html { redirect_to [:account, @parent, :webhooks_outgoing_endpoints], notice: I18n.t("webhooks/outgoing/endpoints.notifications.activated") }
        format.json { render :show, status: :ok, location: [:account, @endpoint] }
      else
        format.html { redirect_to [:account, @parent, :webhooks_outgoing_endpoints], alert: I18n.t("webhooks/outgoing/endpoints.notifications.activation_failed") }
        format.json { render json: @endpoint.errors, status: :unprocessable_entity }
      end
    end
  end

  # DELETE /account/webhooks/outgoing/endpoints/:id/deactivate
  def deactivate
    respond_to do |format|
      if @endpoint.deactivate!
        format.html { redirect_to [:account, @parent, :webhooks_outgoing_endpoints], notice: I18n.t("webhooks/outgoing/endpoints.notifications.deactivated") }
        format.json { render :show, status: :ok, location: [:account, @endpoint] }
      else
        format.html { redirect_to [:account, @parent, :webhooks_outgoing_endpoints], alert: I18n.t("webhooks/outgoing/endpoints.notifications.deactivation_failed") }
        format.json { render json: @endpoint.errors, status: :unprocessable_entity }
      end
    end
  end

  private

  # Marks the endpoint so its next show page displays the full secret, once.
  def reveal_webhook_secret_once(endpoint)
    session[:revealed_webhook_secret_endpoint_id] = endpoint.id
  end

  # Never trust parameters from the scary internet, only allow the white list through.
  def endpoint_params
    strong_params = params.require(:webhooks_outgoing_endpoint).permit(
      :name,
      :url,
      :api_version,
      :scaffolding_absolutely_abstract_creative_concept_id,
      # 🚅 super scaffolding will insert new fields above this line.
      event_type_ids: [],
      # 🚅 super scaffolding will insert new arrays above this line.
    )

    assign_select_options(strong_params, :event_type_ids)
    # 🚅 super scaffolding will insert processing for new fields above this line.

    strong_params
  end
end

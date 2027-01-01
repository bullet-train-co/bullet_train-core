module Api::V1::Webhooks::Outgoing::Endpoints::ControllerBase
  extend ActiveSupport::Concern

  module StrongParameters
    # Only allow a list of trusted parameters through.
    def endpoint_params
      strong_params = params.require(:webhooks_outgoing_endpoint).permit(
        *permitted_fields,
        :url,
        :name,
        :api_version,
        :scaffolding_absolutely_abstract_creative_concept_id,
        :deactivated_at,
        # 🚅 super scaffolding will insert new fields above this line.
        *permitted_arrays,
        event_type_ids: [],
        # 🚅 super scaffolding will insert new arrays above this line.
      )

      process_params(strong_params)

      strong_params
    end
  end

  included do
    account_load_and_authorize_resource :endpoint,
      through: BulletTrain::OutgoingWebhooks.parent_association,
      through_association: :webhooks_outgoing_endpoints,
      member_actions: [:activate, :deactivate, :rotate_secret]

    private

    include StrongParameters
  end

  # GET /api/v1/teams/:team_id/webhooks/outgoing/endpoints
  def index
  end

  # GET /api/v1/webhooks/outgoing/endpoints/:id
  def show
  end

  # POST /api/v1/teams/:team_id/webhooks/outgoing/endpoints
  def create
    if @endpoint.save
      render :show, status: :created, location: [:api, :v1, @endpoint]
    else
      render json: @endpoint.errors, status: :unprocessable_entity
    end
  end

  # PATCH/PUT /api/v1/webhooks/outgoing/endpoints/:id
  def update
    if @endpoint.update(endpoint_params)
      render :show
    else
      render json: @endpoint.errors, status: :unprocessable_entity
    end
  end

  # POST /api/v1/webhooks/outgoing/endpoints/:id/activate
  # Reactivates the endpoint and starts its failure tracking over, like Activate on the endpoint's page.
  def activate
    @endpoint.reactivate!
    render :show
  end

  # POST /api/v1/webhooks/outgoing/endpoints/:id/deactivate
  # Stops deliveries to the endpoint, like Deactivate on the endpoint's page.
  def deactivate
    @endpoint.deactivate!
    render :show
  end

  # POST /api/v1/webhooks/outgoing/endpoints/:id/ping
  def ping
    @endpoint = Webhooks::Outgoing::Endpoint.find(params[:id])
    authorize! :update, @endpoint
    if (event = @endpoint.ping)
      render json: {event_id: event.uuid}, status: :accepted
    else
      render json: {error: "endpoint_deactivated"}, status: :conflict
    end
  end

  # POST /api/v1/webhooks/outgoing/endpoints/:id/rotate_secret
  # Returns the endpoint with its new secret, once.
  def rotate_secret
    @endpoint.rotate_webhook_secret!
    @reveal_webhook_secret = true
    render :show
  end

  # One-way upgrade of a legacy endpoint to the current signature method. Authorized like editing the endpoint
  # (`can?(:edit, endpoint)`), so it's loaded and authorized here rather than as a member action, which would need
  # `manage`. There is deliberately no action that goes back to legacy.
  # POST /api/v1/webhooks/outgoing/endpoints/:id/upgrade_signature
  def upgrade_signature
    @endpoint ||= Webhooks::Outgoing::Endpoint.find(params[:id])
    authorize! :edit, @endpoint
    @endpoint.upgrade_signature!(upgraded_by: current_user)
    render :show
  end

  # DELETE /api/v1/webhooks/outgoing/endpoints/:id
  def destroy
    @endpoint.destroy
  end
end

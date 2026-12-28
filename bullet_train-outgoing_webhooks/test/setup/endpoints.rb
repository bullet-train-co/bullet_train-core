# Workaround to set variables instead of account_load_and_authorize_resource
module EndpointsControllerHooks
  def index
    @endpoints = Team.first.webhooks_outgoing_endpoints
    super
  end

  def show
    @endpoint = Team.first.webhooks_outgoing_endpoints.find(params[:id])
    super
  end

  def create
    @endpoint = Team.first.webhooks_outgoing_endpoints.new(endpoint_params)
    super
  end

  def update
    @endpoint = Team.first.webhooks_outgoing_endpoints.find(params[:id])
    super
  end

  def destroy
    @endpoint = Team.first.webhooks_outgoing_endpoints.find(params[:id])
    super
  end

  def activate
    @endpoint = Team.first.webhooks_outgoing_endpoints.find(params[:id])
    super
  end

  def deactivate
    @endpoint = Team.first.webhooks_outgoing_endpoints.find(params[:id])
    super
  end

  def rotate_secret
    @endpoint = Team.first.webhooks_outgoing_endpoints.find(params[:id])
    super
  end

  def upgrade_signature
    @endpoint = Team.first.webhooks_outgoing_endpoints.find(params[:id])
    super
  end

  # The dummy API has no authentication or abilities; the real API checks `can?(:edit, endpoint)` here.
  def current_user
    nil
  end

  def authorize!(*)
    true
  end
end

Api::V1::Webhooks::Outgoing::EndpointsController.prepend EndpointsControllerHooks

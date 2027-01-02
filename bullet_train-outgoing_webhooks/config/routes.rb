# Each section is skipped when its controllers are disabled (see BulletTrain::OutgoingWebhooks.bundled_account_ui).
# standard:disable Style/MultilineIfModifier
Rails.application.routes.draw do
  extending = {only: []}

  namespace :account do
    shallow do
      # Only the nesting: the owner's own routes, such as Bullet Train's team pages, are the app's.
      model BulletTrain::OutgoingWebhooks.parent_class, extending do
        model "Webhooks::Outgoing::Endpoint" do
          member do
            post :activate
            delete :deactivate
            post :ping
          end

          model "Webhooks::Outgoing::Delivery", only: %i[index show] do
            collection do
              get :redeliver_range, action: :new_redelivery
              post :redeliver_range
            end
            member do
              post :redeliver
            end
            model "Webhooks::Outgoing::DeliveryAttempt", only: %i[index show]
          end

          member do
            post :rotate_secret
            post :rollback_secret
            post :revoke_previous_secret
            post :upgrade_signature
          end
        end
      end
    end
  end if BulletTrain::OutgoingWebhooks.bundled_account_ui

  namespace :api do
    namespace :v1 do
      shallow do
        model BulletTrain::OutgoingWebhooks.parent_class, extending do
          model "Webhooks::Outgoing::Endpoint", defaults: {format: :json} do
            member do
              post :activate
              post :deactivate
              post :ping
              post :rotate_secret
              post :upgrade_signature
            end
          end
          model "Webhooks::Outgoing::Event", only: %i[index show], defaults: {format: :json}
        end
      end
    end
  end if BulletTrain::OutgoingWebhooks.bundled_api
end
# standard:enable Style/MultilineIfModifier

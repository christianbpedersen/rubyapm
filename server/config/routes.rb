Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  # Sign-in and users.
  get "login", to: "sessions#new", as: :login
  post "login", to: "sessions#create"
  delete "logout", to: "sessions#destroy", as: :logout
  # The link's token goes into the session and the browser is redirected,
  # so it never appears in later request paths, logs or traces.
  get "password/:token", to: "password_setups#claim", as: :password_setup
  get "password", to: "password_setups#edit", as: :password_form
  patch "password", to: "password_setups#update"
  resources :users, except: :show do
    post :setup_link, on: :member
  end
  resource :account, only: %i[show update], controller: "account" do
    patch :password
    delete :sessions, action: :sign_out_others, as: :other_sessions
  end
  resources :api_tokens, only: %i[create destroy], path: "account/tokens"
  resource :sso_settings, only: %i[show update], path: "sso"
  get "saml/metadata", to: "saml#metadata", as: :saml_metadata
  get "saml/login", to: "saml#login", as: :saml_login
  post "saml/acs", to: "saml#acs", as: :saml_acs
  delete "account/connections/:client_id", to: "api_tokens#revoke_client", as: :oauth_connection

  # MCP (Streamable HTTP) and the OAuth server its clients sign in with.
  post "mcp", to: "mcp#create"
  match "mcp", to: "mcp#unsupported", via: %i[get delete]
  get ".well-known/oauth-protected-resource(/mcp)", to: "oauth/metadata#protected_resource"
  get ".well-known/oauth-authorization-server", to: "oauth/metadata#authorization_server"
  post "oauth/register", to: "oauth/registrations#create"
  get "oauth/authorize", to: "oauth/authorizations#new"
  post "oauth/authorize", to: "oauth/authorizations#create"
  post "oauth/token", to: "oauth/tokens#create"
  post "oauth/revoke", to: "oauth/tokens#revoke"

  namespace :api do
    namespace :v1 do
      post "ingest", to: "ingest#create"

      # REST API (Api::V1::DataController). :app_id is an app id or
      # name; transaction names go in ?name= because they contain / and #.
      scope controller: :data, format: false do
        get "apps", action: :apps
        scope "apps/:app_id", constraints: { app_id: %r{[^/]+} } do
          get "overview", action: :overview
          get "timeseries", action: :timeseries
          get "transactions", action: :transactions
          get "transaction", action: :transaction
          get "traces/:id", action: :trace
          get "sql", action: :sql
          get "sql/:key", action: :sql_statement
          get "slow_queries", action: :slow_queries
          get "errors", action: :errors
          get "errors/:fingerprint", action: :error
          patch "errors/:fingerprint", action: :update_error
          get "errors/:fingerprint/events", action: :error_events
          get "events/:id", action: :error_event
          get "external", action: :external
          get "deployments", action: :deployments
          get "deployments/:id", action: :deployment
          get "incidents", action: :incidents
        end
      end
    end
  end
  # Public API docs: HTML, Markdown (also as /llms.txt for AI agents), OpenAPI.
  get "docs/api(.:format)", to: "api_docs#show", as: :api_docs, constraints: { format: /html|md/ }
  get "llms.txt", to: "api_docs#llms", as: :llms_txt
  get "api/v1/openapi.json", to: "api_docs#openapi", as: :openapi

  root "apps#index"
  resources :apps, only: %i[index show new create destroy] do
    member do
      get :settings
      post :regenerate_key
    end
    get "transactions", to: "transactions#index", as: :transactions
    get "transaction", to: "transactions#show", as: :transaction
    resources :traces, only: :show
    get "database", to: "database#index", as: :database
    get "sql/:key", to: "database#show", as: :sql
    resources :slow_queries, only: %i[index show], path: "slow-queries"
    get "code", to: "segments#index", as: :segments
    get "segment", to: "segments#show", as: :segment
    get "external", to: "external#index", as: :external
    get "external/:service", to: "external#show", as: :external_host, constraints: { service: %r{[^/]+} }
    get "graphql", to: "graphql#index", as: :graphql
    resources :errors, only: %i[index show], param: :fingerprint do
      patch :status, on: :member
      patch :assign, on: :member
      get "events/:event_id", action: :event, on: :member, as: :event
    end
    get "hosts", to: "hosts#index", as: :hosts
    resources :alerts, except: :show do
      post :test, action: :send_test, on: :member
    end
    resources :deployments, only: %i[index show]
    get "search", to: "search#index", as: :search
  end
end

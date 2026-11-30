# frozen_string_literal: true

require "rack"

# The inbound entry point: verification against the raw bytes, and publication.
RSpec.describe "webhooks" do
  let(:secret) { "whsec_test" }
  let(:body) { JSON.generate({ "type" => "email.delivered", "data" => { "email_id" => "email_123" } }) }
  let(:timestamp) { Time.now.utc.iso8601 }

  # Signed with the SDK's own signer, never with an HMAC written here. A fixture built from a
  # second implementation only proves this spec agrees with itself, and would keep passing if the
  # SDK changed the scheme.
  def signed_headers(id: "evt_1", payload: body, key: secret)
    {
      "HTTP_X_WEBHOOK_ID" => id,
      "HTTP_X_WEBHOOK_TS" => timestamp,
      "HTTP_X_WEBHOOK_SIG" => Mailkube::Webhooks.sign(id: id, timestamp: timestamp, payload: payload, secret: key)
    }
  end

  # Drive the controller as the Rack application it is, so no host Rails application is needed.
  def post_webhook(payload: body, headers: signed_headers, config: app_config(webhook_secret: secret))
    allow(::Rails).to receive(:application).and_return(Struct.new(:config).new(config))
    env = ::Rack::MockRequest.env_for("/webhooks/mailkube", method: "POST", input: payload)
    Mailkube::Rails::WebhooksController.action(:create).call(env.merge(headers))
  end

  it "accepts a correctly signed delivery" do
    status, = post_webhook

    expect(status).to eq(204)
  end

  it "publishes the typed event as one notification" do
    received = []
    subscription = ActiveSupport::Notifications.subscribe("webhook.mailkube") do |*, payload|
      received << payload[:event]
    end

    post_webhook
    ActiveSupport::Notifications.unsubscribe(subscription)

    expect(received.length).to eq(1)
    expect(received.first).to be_a(Mailkube::Events::EmailDeliveredEvent)
    expect(received.first.data.email_id).to eq("email_123")
  end

  it "publishes an event type this SDK release does not model, rather than dropping it" do
    unknown = JSON.generate({ "type" => "email.teleported", "data" => {} })
    received = []
    subscription = ActiveSupport::Notifications.subscribe("webhook.mailkube") { |*, p| received << p[:event] }

    post_webhook(payload: unknown, headers: signed_headers(payload: unknown))
    ActiveSupport::Notifications.unsubscribe(subscription)

    # One notification carrying the SDK's typed event, never one per type: a subscriber deployed
    # before a platform release must not silently stop seeing new events.
    expect(received.first).to be_a(Mailkube::Events::UnknownEvent)
    expect(received.first["type"]).to eq("email.teleported")
  end

  it "refuses a delivery signed with the wrong secret" do
    status, = post_webhook(headers: signed_headers(key: "whsec_wrong"))

    expect(status).to eq(400)
  end

  it "refuses a delivery whose body was altered after signing" do
    # The point of verifying the RAW bytes. Signing one payload and sending another is exactly what
    # re-encoding the body does, and it is why `request.raw_post` is used rather than `params`.
    status, = post_webhook(payload: JSON.generate({ "type" => "email.bounced" }))

    expect(status).to eq(400)
  end

  it "refuses a delivery with no signature headers at all" do
    status, = post_webhook(headers: {})

    expect(status).to eq(400)
  end

  it "answers 500, not 4xx, when no secret is configured" do
    # The sender is behaving correctly and the fault is entirely local, so this has to read as an
    # outage: the platform keeps retrying, and deliveries arriving meanwhile are not discarded.
    status, = post_webhook(config: app_config)

    expect(status).to eq(500)
  end

  it "honours a configured freshness tolerance" do
    stale = (Time.now.utc - 600).iso8601
    headers = {
      "HTTP_X_WEBHOOK_ID" => "evt_1",
      "HTTP_X_WEBHOOK_TS" => stale,
      "HTTP_X_WEBHOOK_SIG" => Mailkube::Webhooks.sign(id: "evt_1", timestamp: stale, payload: body, secret: secret)
    }

    fresh = post_webhook(headers: headers, config: app_config(webhook_secret: secret, webhook_tolerance: 3600))
    strict = post_webhook(headers: headers, config: app_config(webhook_secret: secret, webhook_tolerance: 60))

    expect(fresh.first).to eq(204)
    expect(strict.first).to eq(400)
  end

  it "accepts a signed delivery with forgery protection enabled" do
    # A delivery carries no session and no CSRF token. The session is present here so that
    # forgery protection actually runs: without one, Rails treats the request as exempt and this
    # spec would pass even with the skip removed.
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true

    status, = post_webhook(headers: signed_headers.merge("rack.session" => {}))

    expect(status).to eq(204)
  ensure
    ActionController::Base.allow_forgery_protection = original
  end

  describe "the registration handshake" do
    # mailkube keeps an endpoint URL only after GET <url>?hub.mode=subscribe&hub.challenge=<token>
    # answers 200 with the token as the body. The rule matches the Django integration's: mode
    # "subscribe" and a challenge of 1 to 256 characters.
    #
    # The application carries no signing secret: mailkube shows it only after registration
    # succeeds, so the probe must be answered before one can exist.
    def probe(query)
      allow(::Rails).to receive(:application).and_return(Struct.new(:config).new(app_config))
      env = ::Rack::MockRequest.env_for("/webhooks/mailkube?#{query}", method: "GET")
      status, headers, body = Mailkube::Rails::WebhooksController.action(:handshake).call(env)
      [status, headers, body.to_enum(:each).to_a.join]
    end

    it "echoes the challenge as plain text with no signing secret configured" do
      allow(Mailkube::Rails::Config).to receive(:webhook_secret).and_call_original

      status, headers, body = probe("hub.mode=subscribe&hub.challenge=a1b2c3")

      expect(Mailkube::Rails::Config).not_to have_received(:webhook_secret)
      expect(status).to eq(200)
      expect(headers["content-type"]).to start_with("text/plain")
      expect(body).to eq("a1b2c3")
    end

    it "echoes a challenge of exactly 256 characters" do
      challenge = "x" * 256

      status, _, body = probe("hub.mode=subscribe&hub.challenge=#{challenge}")

      expect(status).to eq(200)
      expect(body).to eq(challenge)
    end

    {
      "no query at all" => "",
      "another mode" => "hub.mode=unsubscribe&hub.challenge=a1b2c3",
      "no mode" => "hub.challenge=a1b2c3",
      "no challenge" => "hub.mode=subscribe",
      "an empty challenge" => "hub.mode=subscribe&hub.challenge=",
      "a challenge of 257 characters" => "hub.mode=subscribe&hub.challenge=#{"x" * 257}",
      "a challenge sent as a list" => "hub.mode=subscribe&hub.challenge[]=a1b2c3"
    }.each do |description, query|
      it "refuses a handshake with #{description}" do
        status, headers, body = probe(query)

        expect(status).to eq(400)
        expect(headers["content-type"]).to start_with("text/plain")
        expect(body).to eq("bad handshake")
      end
    end

    it "answers both methods on one path through the routes the README draws" do
      routes = ActionDispatch::Routing::RouteSet.new
      routes.draw do
        get "/webhooks/mailkube", to: Mailkube::Rails::WebhooksController.action(:handshake)
        post "/webhooks/mailkube", to: Mailkube::Rails::WebhooksController.action(:create)
      end
      allow(::Rails).to receive(:application).and_return(Struct.new(:config).new(app_config(webhook_secret: secret)))
      probe_env = ::Rack::MockRequest.env_for("/webhooks/mailkube?hub.mode=subscribe&hub.challenge=a1b2c3")
      delivery_env = ::Rack::MockRequest.env_for("/webhooks/mailkube", method: "POST", input: body)

      handshake_status, _, handshake_body = routes.call(probe_env)
      delivery_status, = routes.call(delivery_env.merge(signed_headers))

      expect([handshake_status, handshake_body.to_enum(:each).to_a.join]).to eq([200, "a1b2c3"])
      expect(delivery_status).to eq(204)
    end
  end

  it "is not loaded by requiring the gem" do
    # The controller subclasses ActionController::Base, and a worker that only sends mail must not
    # be made to load ActionController. The spec suite requires it explicitly; `lib/mailkube/rails.rb`
    # must not.
    entrypoint = File.read(File.expand_path("../lib/mailkube/rails.rb", __dir__))

    expect(entrypoint).not_to include("webhooks_controller")
  end
end

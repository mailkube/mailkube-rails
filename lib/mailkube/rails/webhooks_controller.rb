# frozen_string_literal: true

require "action_controller"

require_relative "config"

module Mailkube
  module Rails
    # The inbound entry point: answer the registration handshake, verify a delivery, then publish it.
    #
    # This file is **not** required by `lib/mailkube/rails.rb`. It is reached through the routes an
    # application writes, so a worker that only sends mail never loads ActionController.
    #
    # ## No engine, deliberately
    #
    # A mountable engine would force a path on every host application and drag `isolate_namespace`
    # plus generator machinery along for one endpoint. Consumers write three lines instead, which
    # also means they choose the path, the constraints and the middleware:
    #
    #     require "mailkube/rails/webhooks_controller"
    #     get "/webhooks/mailkube", to: Mailkube::Rails::WebhooksController.action(:handshake)
    #     post "/webhooks/mailkube", to: Mailkube::Rails::WebhooksController.action(:create)
    #
    # Both routes name the same path: mailkube probes the URL it was given with a GET and follows
    # no redirect, so the handshake cannot live anywhere else.
    #
    # The `.action(...)` form rather than the `"controller#action"` string: a gem's `lib/` is
    # on `$LOAD_PATH` but is not an autoload path, so the string form would resolve to a constant
    # Zeitwerk has never been told about and raise at the first request. The explicit `require` is
    # what makes the constant exist, and is the reason this file can stay off the boot path.
    #
    # This differs from the Laravel integration, where a package registering a route is completely
    # idiomatic and the route is registered for you behind an off-by-default setting.
    #
    # ## It contains no cryptography
    #
    # Verification is the SDK's, in one call. This class adapts Rails' request object to it and
    # publishes the result. See `.rules/INTEGRATION_CONTRACT.md`.
    class WebhooksController < ::ActionController::Base
      # The notification this controller publishes on a verified delivery.
      NOTIFICATION = "webhook.mailkube"

      # The longest `hub.challenge` the handshake echoes. mailkube sends 32 hex characters.
      MAX_CHALLENGE_LENGTH = 256

      # A webhook POST is machine-to-machine and cannot carry a CSRF token, so the check is skipped
      # rather than left to reject every delivery. The signature is what authenticates the request,
      # and it is strictly stronger: CSRF protection proves a browser session, while the HMAC
      # proves the sender holds the endpoint secret. The skip names no action, so it covers the
      # handshake too, which a GET would pass in any case.
      #
      # This class subclasses `ActionController::Base`, never the host's `ApplicationController`,
      # so the host's authentication filters and browser checks do not reach either action.
      skip_forgery_protection

      # Answer mailkube's registration handshake.
      #
      # mailkube keeps an endpoint URL only after `GET <url>?hub.mode=subscribe&hub.challenge=<token>`
      # answers 200 with the token as the body. No signing secret is read: mailkube shows the secret
      # only after registration succeeds, so the probe has to be answered before one can exist.
      #
      # Answers 200 with the challenge as `text/plain`, and 400 with `bad handshake` otherwise.
      #
      # @return [void]
      def handshake
        challenge = subscribe_challenge(request.query_parameters)
        return render(plain: "bad handshake", status: :bad_request) if challenge.nil?

        render plain: challenge
      end

      # Receive one webhook delivery.
      #
      # Answers 204 on success, 400 when verification fails, and 500 when no secret is configured.
      #
      # @return [void]
      def create
        secret = Config.webhook_secret(::Rails.application.config)
        # 500, not 4xx. The sender is behaving correctly and the fault is entirely local, so this
        # must read as an outage: the platform then keeps retrying, and the deliveries that arrive
        # while the secret is missing are not silently discarded.
        return head(:internal_server_error) if secret.nil?

        event = Mailkube::Webhooks.verify(
          payload: request.raw_post, headers: header_hash, secret: secret, **tolerance_argument
        )
        ActiveSupport::Notifications.instrument(NOTIFICATION, event: event)
        head :no_content
      rescue Mailkube::SignatureVerificationError, Mailkube::Error
        # A malformed or unverifiable delivery is the sender's problem and a retry cannot fix it,
        # so it is refused rather than retried. The reason is deliberately not reported: an
        # endpoint that distinguishes "bad signature" from "stale timestamp" is an oracle.
        head :bad_request
      end

      private

      # The challenge to echo, or nil when the query is not a well-formed subscribe handshake.
      #
      # The one definition of the handshake rule: mode `subscribe` and a challenge of 1 to
      # {MAX_CHALLENGE_LENGTH} characters. A challenge sent as a list or a nested hash is refused
      # rather than stringified and echoed.
      #
      # @param query [Hash{String => Object}] the parsed query string.
      # @return [String, nil] the challenge, or nil.
      def subscribe_challenge(query)
        challenge = query["hub.challenge"]
        return nil unless query["hub.mode"] == "subscribe" && challenge.is_a?(String)

        challenge.length.between?(1, MAX_CHALLENGE_LENGTH) ? challenge : nil
      end

      # The freshness window, as a splattable hash, or empty to accept the SDK's default.
      #
      # Only the optional argument travels in a splat: the three required ones are named at the
      # call site so Steep checks them against the SDK's own signature. Omitted rather than passed
      # as nil, because nil would be a value the SDK has to interpret rather than an absent one.
      #
      # @return [Hash{Symbol => Integer}] `{tolerance: n}`, or empty.
      def tolerance_argument
        tolerance = Config.webhook_tolerance(::Rails.application.config)
        tolerance.nil? ? {} : { tolerance: tolerance }
      end

      # Convert the Rack environment into the plain Hash the SDK reads headers from.
      #
      # The SDK would also take `request.headers` as it is. `ActionDispatch::Http::Headers` is
      # `Enumerable` rather than a Hash and yields CGI env names (`HTTP_X_WEBHOOK_ID`), and the
      # SDK's normalization iterates any such mapping and strips the `HTTP_` prefix, in every
      # `mailkube` release this gem allows. The conversion here passes the request headers only,
      # never the rest of the Rack environment.
      #
      # The conversion is generic rather than a list of the three headers the SDK reads today.
      # Naming them would put a copy of the signature scheme's header set in this repository, and
      # the copy would silently stop working the day the scheme grows a fourth.
      #
      # @return [Hash{String => String}] the request headers, in `x-webhook-id` form.
      def header_hash
        headers = {} #: Hash[String, String]
        request.env.each do |name, value|
          next unless name.is_a?(String) && name.start_with?("HTTP_") && value.is_a?(String)

          headers[name.delete_prefix("HTTP_").downcase.tr("_", "-")] = value
        end
        headers
      end
    end
  end
end

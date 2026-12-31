# frozen_string_literal: true

module ActionPushNative
  module Service
    class Apns
      include NetworkErrorHandling
      prepend Instrumentation

      def initialize(config)
        @config = config
      end

      def push(notification)
        notification.apple_data = ApnoticLegacyConverter.convert(notification.apple_data) if notification.apple_data.present?

        headers, payload = headers_from(notification), payload_from(notification)
        Rails.logger.info("Pushing APNs notification: #{headers[:"apns-id"].to_s.inspect}")
        response = httpx_session.post("3/device/#{notification.token}", json: payload, headers: headers)
        handle_error(response) if response.error
      end

      private
        attr_reader :config

        PRIORITIES = { high: 10, normal: 5 }.freeze
        HEADERS = %i[ apns-id apns-push-type apns-priority apns-topic apns-expiration apns-collapse-id ].freeze

        def headers_from(notification)
          push_type = notification.apple_data&.dig(:aps, :"content-available") == 1 ? "background" : "alert"
          custom_apple_headers = notification.apple_data&.slice(*HEADERS) || {}

          {
            "apns-push-type": push_type,
            "apns-id": SecureRandom.uuid,
            "apns-priority": notification.high_priority ? PRIORITIES[:high] : PRIORITIES[:normal],
            "apns-topic": config.fetch(:topic)
          }.merge(custom_apple_headers).compact
        end

        def payload_from(notification)
          payload = \
            {
              aps: {
                alert: { title: notification.title, body: notification.body },
                badge: notification.badge,
                "thread-id": notification.thread_id,
                sound: notification.sound
              }
            }

          payload = payload.merge notification.data if notification.data.present?
          custom_apple_payload = notification.apple_data&.except(*HEADERS) || {}
          payload = payload.deep_merge custom_apple_payload

          payload.dig(:aps, :alert)&.compact!
          payload[:aps]&.compact_blank!
          payload.compact
        end

        HTTPX_SESSIONS_KEY = :action_push_native_apns_httpx_sessions

        def httpx_session
          ActiveSupport::IsolatedExecutionState[HTTPX_SESSIONS_KEY] ||= {}
          ActiveSupport::IsolatedExecutionState[HTTPX_SESSIONS_KEY][config] ||= HttpxSession.new(config)
        end

        def handle_error(response)
          if response.is_a?(HTTPX::ErrorResponse)
            handle_network_error(response.error)
          else
            handle_apns_error(response)
          end
        end

        def handle_apns_error(response)
          status = response.status
          reason = JSON.parse(response.body.to_s)["reason"] unless response.body.empty?

          Rails.logger.error("APNs response error #{status}: #{reason}") if reason

          error_class = \
            case [ status, reason ]
            in [ 400, "BadDeviceToken" ]
              ActionPushNative::TokenError
            in [ 400, "DeviceTokenNotForTopic" ]
              ActionPushNative::BadDeviceTopicError
            in [ 400, _ ]
              ActionPushNative::BadRequestError
            in [ 403, _ ]
              ActionPushNative::ForbiddenError
            in [ 404, _ ]
              ActionPushNative::NotFoundError
            in [ 410, _ ]
              ActionPushNative::TokenError
            in [ 413, _ ]
              ActionPushNative::PayloadTooLargeError
            in [ 429, _ ]
              ActionPushNative::TooManyRequestsError
            in [ 503, _ ]
              ActionPushNative::ServiceUnavailableError
            else
              ActionPushNative::InternalServerError
            end

          raise error_class.new(reason, service: :apns, status: status, reason: reason,
            retry_after: response.headers["retry-after"])
        end
    end
  end
end

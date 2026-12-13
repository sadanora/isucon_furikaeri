# frozen_string_literal: true

module Isureal
  class App
    def get_notifications_handler
      session = current_session
      connected_at = db.get_value!('SELECT clock_timestamp()')
      status 200
      headers['content-type'] = 'text/event-stream'
      body(lambda do |stream|
        notification_hub.subscribe(stream, session.user_id, session.region, connected_at)
      end)
    end
  end
end

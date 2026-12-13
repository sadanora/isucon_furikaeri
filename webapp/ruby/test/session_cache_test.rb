# frozen_string_literal: true

require 'minitest/autorun'
require 'tempfile'
require_relative '../lib/isureal/session_cache'

class SessionCacheTest < Minitest::Test
  def test_concurrent_readers_process_each_invalidation_once
    Tempfile.create('invalidations') do |log|
      cache = Isureal::SessionCache.new(nil, invalidation_log: log.path)
      # LISTEN 接続を使わず、ワーカー起動直後の状態を再現する
      cache.instance_variable_set(:@log_pos, 0)
      cache.instance_variable_set(:@ready, true)
      session = Struct.new(:user_id, :token_hash).new('a' * 36, 'token')

      10.times do |i|
        cache.store(session, cache.generation)
        assert_equal session, cache.fetch('token')
        log.puts session.user_id
        log.flush
        gate = Queue.new
        readers = Array.new(16) { Thread.new { gate.pop; cache.fetch('token') } }
        gate.close
        assert_equal [nil], readers.map(&:value).uniq
        assert_equal i + 1, cache.generation
      end
    end
  end
end

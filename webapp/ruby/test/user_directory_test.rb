# frozen_string_literal: true

require_relative 'test_helper'

class UserDirectoryTest < Minitest::Test
  def test_sorted_keeps_old_snapshot_and_updates_normalized_names
    directory = Isureal::UserDirectory.new
    rows = [
      { id: '1', username: 'bob', display_name: 'Straße', status: 'active', search_seq: 1 },
      { id: '2', username: 'alice', display_name: "Cafe\u0301", status: 'active', search_seq: 2 },
    ]
    db = Object.new
    db.define_singleton_method(:select) { |*| rows.map { |row| row.merge(total: rows.size) } }

    before = directory.sorted(db)
    assert_equal %w[alice bob], before.map(&:username)
    assert_equal %w[café strasse], before.map(&:search_name)
    assert_same before, directory.sorted(db)

    rows[0] = rows[0].merge(display_name: 'BOB', status: 'deleted', search_seq: 3)
    after = directory.sorted(db)
    assert_equal 'bob', after.last.search_name
    refute after.last.active
    assert_equal 'strasse', before.last.search_name
    assert before.last.active
  end
end

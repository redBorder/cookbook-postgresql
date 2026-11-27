# ruby test/helper_test.rb
require 'minitest/autorun'
require_relative '../resources/libraries/helper'

class HelperTest < Minitest::Test
  include Postgresql::Helper

  def test_scram_verifier_matches_postgresql_format
    # same vector as redborder-openbao rotate_test.go
    assert_equal 'SCRAM-SHA-256$4096:MDEyMzQ1Njc4OWFiY2RlZg==$1asHMbH2my37rP6NwUFN+2R8TdQH62n1sUt37vYmrdg=:NzWfkwfUXAEhu4qk7VI4+OobFAOX1J1vq5shICwNaKc=',
                 scram_verifier('secretpass', '0123456789abcdef')
    refute_equal scram_verifier('x'), scram_verifier('x')
  end

  def test_scram_matches
    v = scram_verifier('secretpass')
    assert scram_matches?(v, 'secretpass')
    refute scram_matches?(v, 'other')
    refute scram_matches?('', 'secretpass')
    refute scram_matches?('md5abc', 'secretpass')
    assert scram_matches?(scram_verifier('p', 'saltsaltsaltsalt', 10), 'p')
  end
end

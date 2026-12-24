# frozen_string_literal: true

require_relative "config/environment"

run lambda { |_env|
  [200, { "content-type" => "text/plain", "content-length" => "2" }, ["ok"]]
}

# frozen_string_literal: true

task :test do
  Dir["test/**/*_test.rb"].sort.each do |file|
    ruby "-Ilib:test", file
  end
end

task :benchmark do
  ruby "benchmark/compare.rb"
end

load File.expand_path("lib/tasks/hybrid_load.rake", __dir__)

task default: :test

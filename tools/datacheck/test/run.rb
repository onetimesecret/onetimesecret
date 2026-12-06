# tools/datacheck/test/run.rb
#
# frozen_string_literal: true

# Runs the whole suite:
#
#   BUNDLE_GEMFILE=tools/datacheck/Gemfile bundle exec ruby tools/datacheck/test/run.rb
Dir.glob(File.join(__dir__, '*_test.rb')).each { |file| require file }

ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
require "rails/test_help"
Dir[File.expand_path("support/**/*.rb", __dir__)].each { |f| require f }

module ActiveSupport
  class TestCase
    # Run tests in parallel with specified workers
    parallelize(workers: :number_of_processors)

    # Setup all fixtures in test/fixtures/*.yml for all tests in alphabetical order.
    fixtures :all

    # Tests that boot a real server commit its heartbeats to this worker's
    # database, where a stale "web" one would read as "the server is down".
    setup { Heartbeat.delete_all }

    # Add more helper methods to be used by all tests here...
  end
end

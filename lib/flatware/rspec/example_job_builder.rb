# frozen_string_literal: true

require 'rspec/core/sandbox'
require 'drb/drb'
require 'fileutils'
require 'flatware/serialized_exception'

module Flatware
  module RSpec
    # groups examples into one job per worker.
    # reads from persisted example statuses, if available,
    # and attempts to ballence the jobs accordingly.
    class ExampleJobBuilder
      attr_reader :args, :workers

      def initialize(args, workers:)
        @args = args
        @workers = workers

        load_configuration_and_examples
      end

      def jobs
        timed_examples, untimed_examples = timed_and_untimed_examples
        buckets = Array.new([@examples_to_run.size, workers].min) { Bucket.new }

        balance_jobs(
          buckets: buckets,
          timed_examples: timed_examples,
          untimed_examples: untimed_examples
        )
      end

      private

      def balance_jobs(buckets:, timed_examples:, untimed_examples:)
        timed_examples.each do |(example_id, time)|
          buckets.min_by(&:runtime).add_example(example_id, time)
        end

        untimed_examples.each_with_index do |example_id, index|
          offset = (timed_examples.size + index) % buckets.size
          buckets[offset].add_example(example_id)
        end

        buckets.map { |bucket| Job.new(bucket.examples, args) }
      end

      def timed_and_untimed_examples
        timed_examples = []
        untimed_examples = []

        @examples_to_run.each do |example_id|
          if (time = example_runtimes[example_id])
            timed_examples << [example_id, time]
          else
            untimed_examples << example_id
          end
        end

        [timed_examples.sort_by! { |(_id, time)| -time }, untimed_examples]
      end

      def load_persisted_example_statuses
        ::RSpec::Core::ExampleStatusPersister.load_from(@example_status_persistence_file_path || '')
      end

      def example_runtimes
        @example_runtimes ||= load_persisted_example_statuses.each_with_object({}) do |status_entry, runtimes|
          next unless status_entry.fetch(:status) =~ /pass/i

          runtimes[status_entry[:example_id]] = status_entry[:run_time].to_f
        end
      end

      def load_configuration_and_examples
        configuration = ::RSpec.configuration
        configuration.define_singleton_method(:command) { 'rspec' }

        ::RSpec::Core::ConfigurationOptions.new(args).configure(configuration)

        @example_status_persistence_file_path = configuration.example_status_persistence_file_path

        # Load spec files in a fork to avoid polluting the parent process,
        # otherwise the actual execution will return warnings for redefining constants
        # and shared example groups.
        @examples_to_run = within_forked_process { load_examples_to_run(configuration) }
      end

      def within_forked_process
        # Generate unique endpoint for temporary DRb server
        socket_file = "/tmp/flatware-example-builder-#{Process.pid}-#{Time.now.to_f}.sock"
        endpoint = "drbunix:#{socket_file}"

        # Container to store result from child process
        result_container = { data: nil, error: nil, completed: false }

        # Ensure any existing DRb thread is running
        DRb.start_service unless DRb.thread

        # Start temporary DRb server in parent
        server = DRb::DRbServer.new(endpoint, result_container, verbose: Flatware.verbose?)

        begin
          pid = fork do
            $stdout = File.new(File::NULL, 'w')

            # Start DRb in child process
            DRb.start_service

            # Connect to parent's temporary DRb server
            retrying_drb_connection(times: 10, wait: 0.1) do
              remote_container = DRbObject.new_with_uri(endpoint)

              begin
                # Execute block and store result
                data = yield
                remote_container[:data] = data
                remote_container[:completed] = true
              rescue StandardError => e
                remote_container[:error] = Flatware::SerializedException.from(e)
                remote_container[:completed] = true
              ensure
                # Explicitly stop DRb service in child to close connection cleanly
                DRb.stop_service
                # Small delay to ensure the DRb thread finishes sending data
                sleep 0.05
              end
            end

            # Ensure child exits cleanly
            exit(0)
          end

          # Wait for child to complete with timeout
          timeout_seconds = 30
          start_time = Time.now

          while !result_container[:completed] && (Time.now - start_time) < timeout_seconds
            sleep 0.05
            # Check if child process is still alive
            break unless Process.waitpid(pid, Process::WNOHANG).nil?
          end

          # Ensure child process has exited
          begin
            Process.waitpid(pid)
          rescue StandardError
            nil
          end

          # Give DRb server thread time to finish processing any remaining operations
          # This prevents "connection closed" errors in CI environments
          if result_container[:completed]
            sleep 0.1
            # Allow the DRb server thread to complete its work
            Thread.pass
          end

          # Handle results
          if result_container[:error]
            # Re-raise the exception from the child process
            error = result_container[:error]
            raise "#{error.class}: #{error.message}"
          end
          raise 'Child process failed to return result' unless result_container[:completed]

          result_container[:data]
        ensure
          # Stop the temporary DRb server
          server&.stop_service
          # Clean up socket file
          FileUtils.rm_f(socket_file)
        end
      end

      def retrying_drb_connection(times:, wait:)
        tries = 0
        begin
          yield
        rescue DRb::DRbConnError
          raise if (tries += 1) >= times

          sleep wait
          retry
        end
      end

      def load_examples_to_run(configuration)
        configuration.load_spec_files

        # If there's an error loading spec files, raise an error instead of exiting.
        # The error will be captured by within_forked_process and properly handled.
        raise 'RSpec configuration failed to load spec files' if ::RSpec.world.wants_to_quit

        ::RSpec.world.ordered_example_groups.flat_map(&:descendants).flat_map(&:filtered_examples).map(&:id)
      end

      class Bucket
        attr_reader :examples, :runtime

        def initialize
          @examples = []
          @runtime = 0
        end

        def add_example(example_id, runtime = 0)
          @examples << example_id
          @runtime += runtime
        end
      end
    end
  end
end

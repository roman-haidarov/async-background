# frozen_string_literal: true

module Async
  module Background
    class Runner
      module QueueExecution
        private

        def setup_queue(queue_socket_dir, queue_db_path, queue_mmap)
          @queue_saturated = false
          @listen_queue = !queue_socket_dir.nil? && !isolated_worker?
          return unless @listen_queue

          require_relative '../queue/client'
          require_relative '../queue/socket_waker'
          require_relative '../queue/store'

          @queue_store = Queue::Store.new(
            path: queue_db_path || Queue::Store.default_path,
            options: { mmap: queue_mmap }
          )

          @queue_waker = Queue::SocketWaker.new(queue_socket_path(queue_socket_dir))
          @queue_waker.open!
          recover_queue_jobs
        end

        def start_queue_listener
          @queue_waker.start_accept_loop

          @services.spawn(name: 'queue-listener') do
            logger.info { "Async::Background queue: listening on worker #{worker_index}" }

            failures = 0

            while running?
              begin
                @queue_waker.wait(timeout: next_wait_timeout)
                break unless running?

                dispatch_available_queue_jobs
                failures = 0
              rescue StandardError => e
                failures += 1
                backoff = [QUEUE_ERROR_BACKOFF * failures, QUEUE_POLL_INTERVAL].min
                logger.error('Async::Background') do
                  "queue listener: #{e.class} #{e.message}; retrying in #{backoff}s"
                end
                shutdown.wait(backoff)
              end
            end
          end
        end

        def next_wait_timeout
          return QUEUE_POLL_INTERVAL if @queue_saturated

          next_due = @queue_store.next_pending_run_at
          return QUEUE_POLL_INTERVAL unless next_due

          remaining = next_due - realtime_now
          return MIN_QUEUE_WAIT if remaining <= 0

          [remaining, QUEUE_POLL_INTERVAL].min
        end

        def run_queue_job(job_task, job)
          class_name = job[:class_name]
          job_class = resolve_job_class(class_name)
          options = parse_job_options(job[:options])
          return unless start_queue_job!(job, class_name)

          metrics.job_started(nil)
          metrics_started = true
          started_at = monotonic_now
          job_task.with_timeout(options.timeout) { job_class.perform_now(*job[:args]) }
          complete_queue_job!(job, class_name, monotonic_now - started_at)
        rescue ConfigError => e
          record_invalid_queue_job!(job, class_name, e)
        rescue Runtime::TimeoutError => e
          handle_queue_failure(job, options, e, started_at, timeout: true)
        rescue StandardError => e
          handle_queue_failure(job, options, e, started_at, timeout: false)
        ensure
          metrics.job_stopped(nil) if metrics_started
        end

        def handle_queue_failure(job, options, error, started_at, timeout:)
          class_name = job[:class_name]
          message = timeout ? "timed out after #{options&.timeout}s" : "#{error.class} #{error.message}"
          duration = started_at && (monotonic_now - started_at)
          result = @queue_store.retry_or_fail(
            job[:id],
            claim_token: job[:claim_token],
            error_class: error.class,
            error_message: timeout ? message : error.message,
            fallback_options: options,
            duration_ms: duration_ms(duration)
          )
          return log_stale_queue_failure(job, class_name, timeout) unless result

          timeout ? metrics.job_timed_out(nil) : metrics.job_failed(nil, error)
          if result == :retried
            log_queue_retry(job, class_name, message, options)
          else
            log_queue_failure(class_name, message, timeout ? nil : error.backtrace)
          end
        end

        def parse_job_options(raw)
          raw ||= Job::EMPTY_OPTIONS
          return Job::DEFAULT_OPTIONS if raw.is_a?(Hash) && raw.empty?

          Job::Options.new(**raw)
        rescue ArgumentError, TypeError => e
          raise ConfigError, "invalid queue options: #{e.message}"
        end

        def isolated_worker?
          ENV.fetch('ISOLATION_FORKS', '').split(',').map(&:to_i).include?(worker_index)
        end

        def queue_socket_path(directory)
          File.join(directory, "async_bg_worker_#{worker_index}.sock")
        end

        def recover_queue_jobs
          recovered = @queue_store.recover(worker_index)
          logger.info { "Async::Background queue: recovered #{recovered} stale jobs" } if recovered.positive?
        end

        def dispatch_available_queue_jobs
          @queue_saturated = false

          while running?
            if @jobs.size >= @semaphore.limit
              @queue_saturated = true
              return
            end

            job = @queue_store.fetch(worker_index)
            return if job.nil?

            spawn_job { |job_task| run_queue_job(job_task, job) }
          end
        end

        def start_queue_job!(job, class_name)
          return true if @queue_store.mark_started!(job[:id], claim_token: job[:claim_token])

          logger.warn('Async::Background') do
            "queue(#{class_name}): lost lease before start for job #{job[:id]}, ignored"
          end
          false
        end

        def complete_queue_job!(job, class_name, duration)
          if @queue_store.complete(job[:id], claim_token: job[:claim_token], duration_ms: duration_ms(duration))
            metrics.job_succeeded(nil, duration)
            logger.info('Async::Background') do
              "queue(#{class_name}): completed in #{duration.round(2)}s"
            end
          else
            logger.warn('Async::Background') do
              "queue(#{class_name}): complete: stale lease for job #{job[:id]}, ignored"
            end
          end
        end

        def record_invalid_queue_job!(job, class_name, error)
          recorded = @queue_store.fail(
            job[:id],
            claim_token: job[:claim_token],
            error_class: error.class,
            error_message: error.message
          )
          metrics.job_failed(nil, error) if recorded
          logger.error('Async::Background') do
            "queue(#{class_name}): #{error.class} #{error.message}"
          end
        end

        def log_stale_queue_failure(job, class_name, timeout)
          logger.warn('Async::Background') do
            kind = timeout ? 'timeout' : 'failure'
            "queue(#{class_name}): #{kind} on stale lease for job #{job[:id]}, ignored"
          end
        end

        def log_queue_retry(_job, class_name, message, options)
          @queue_waker&.signal
          logger.warn('Async::Background') do
            "queue(#{class_name}): #{message}; retry #{options&.next_attempt}/#{options&.retry}"
          end
        end

        def log_queue_failure(class_name, message, backtrace)
          tail = backtrace ? "\n#{backtrace.join("\n")}" : ''
          logger.error('Async::Background') { "queue(#{class_name}): #{message}#{tail}" }
        end

        def duration_ms(duration)
          return if duration.nil? || duration.negative?

          (duration * 1000).to_i
        end
      end
    end
  end
end

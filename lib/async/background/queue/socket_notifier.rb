# frozen_string_literal: true

require 'socket'

require_relative '../clock'

module Async
  module Background
    module Queue
      class SocketNotifier
        include Clock

        # Errors that indicate a worker is unavailable - silently skip and try the next.
        UNAVAILABLE = [
          Errno::ENOENT,        # Socket file doesn't exist (worker hasn't started yet)
          Errno::ECONNREFUSED,  # File exists but no one listening (worker died)
          Errno::EPIPE,         # Connection broken during write
          Errno::ECONNRESET     # Connection reset by peer
        ].freeze

        DEAD_WORKER_TTL = 5.0
        WAKE_BYTE = "\x01"

        def initialize(socket_dir:, total_workers:)
          @socket_dir = socket_dir
          @total_workers = total_workers
          @paths = build_paths
          @dead_until = Array.new([@total_workers, 0].max, 0.0)
          @sockets = Array.new(@dead_until.size)
          @sockets_lock = Thread::Mutex.new
          @cursor = 0
        end

        def notify_all
          return false if @total_workers <= 0

          now = monotonic_now
          start = advance_cursor

          @total_workers.times do |offset|
            index = (start + offset) % @total_workers
            return true if notify_one(index, now)
          end

          false
        end

        def close
          sockets = @sockets_lock.synchronize { @sockets.compact.tap { @sockets.fill(nil) } }
          sockets.each do |socket|
            socket.close
          rescue IOError
            nil
          end
          nil
        end

        private

        def build_paths
          return [].freeze if @total_workers <= 0

          Array.new(@total_workers) do |index|
            File.join(@socket_dir, "async_bg_worker_#{index + 1}.sock").freeze
          end.freeze
        end

        def advance_cursor
          @cursor = (@cursor + 1) % @total_workers
        end

        def notify_one(index, now)
          return false if @dead_until[index] > now

          socket = @sockets[index]
          return true if socket && wake?(index, socket)

          wake!(index, connect(index))
        rescue *UNAVAILABLE
          mark_dead(index, now)
          false
        rescue StandardError => e
          mark_dead(index, now)
          begin
            Console.logger.warn(self) do
              "SocketNotifier#notify_one(#{index + 1}) failed: #{e.class} #{e.message}"
            end
          rescue StandardError
            nil
          end
          false
        end

        def connect(index)
          socket = UNIXSocket.new(@paths[index])
          published = @sockets_lock.synchronize { @sockets[index] ||= socket }
          socket.close unless published.equal?(socket)
          published
        end

        def wake?(index, socket)
          wake!(index, socket)
        rescue IOError, SystemCallError
          false
        end

        def wake!(index, socket)
          socket.write_nonblock(WAKE_BYTE)
          true
        rescue IO::WaitWritable
          true
        rescue StandardError
          disconnect(index, socket)
          raise
        end

        def disconnect(index, socket)
          @sockets_lock.synchronize { @sockets[index] = nil if @sockets[index].equal?(socket) }
          socket.close
        rescue IOError
          nil
        end

        def mark_dead(index, now)
          @dead_until[index] = now + DEAD_WORKER_TTL
        end
      end
    end
  end
end

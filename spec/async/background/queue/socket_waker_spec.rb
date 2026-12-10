# frozen_string_literal: true

require 'spec_helper'
require 'socket'
require 'async/background/queue/socket_waker'

RSpec.describe Async::Background::Queue::SocketWaker, type: :unit do
  let(:path) { temp_socket_path }

  it 'signals when a wake byte arrives, not only when the client disconnects' do
    waker = described_class.new(path)
    waker.open!
    elapsed = nil

    with_scheduler do
      waker.start_accept_loop

      waiter = Async::Background::Runtime.spawn { waker.wait(timeout: 2.0) }
      client = UNIXSocket.new(path)
      begin
        client.write("\x01")
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        waiter.wait
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      ensure
        client.close
        waker.close
      end
    end

    expect(elapsed).to be < 0.5
  end

  it 'closes promptly while a producer keeps its connection open' do
    waker = described_class.new(path)
    waker.open!
    elapsed = nil
    client = nil

    with_scheduler do
      waker.start_accept_loop

      waiter = Async::Background::Runtime.spawn { waker.wait(timeout: 2.0) }
      client = UNIXSocket.new(path)
      client.write("\x01")
      waiter.wait

      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      waker.close
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    end

    expect(elapsed).to be < 0.5
  ensure
    client&.close
  end

  it 'closes client sockets that no handler closed' do
    waker = described_class.new(path)
    waker.open!
    client, peer = UNIXSocket.pair
    waker.instance_variable_get(:@sockets)[client] = true

    waker.close

    expect(client).to be_closed
    expect(waker.instance_variable_get(:@sockets)).to be_empty
  ensure
    peer&.close
  end
end

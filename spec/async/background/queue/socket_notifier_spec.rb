# frozen_string_literal: true

require 'spec_helper'
require 'socket'
require 'async/background/queue/socket_notifier'

RSpec.describe Async::Background::Queue::SocketNotifier, type: :unit do
  let(:total_workers) { 4 }
  let(:live_worker) { 2 }
  let(:socket_dir) { temp_socket_dir }
  let(:notifier) { described_class.new(socket_dir: socket_dir, total_workers: total_workers) }

  def socket_path(worker_index)
    File.join(socket_dir, "async_bg_worker_#{worker_index}.sock")
  end

  def listen!(worker_index)
    server = UNIXServer.new(socket_path(worker_index))
    bytes = Queue.new
    thread = Thread.new do
      loop do
        client = server.accept
        clients << client
        Thread.new do
          while (byte = client.read(1))
            bytes << byte
          end
        rescue IOError, Errno::ECONNRESET
        ensure
          client.close
        end
      end
    rescue IOError, Errno::EBADF, Errno::EINVAL
    end
    [server, thread, bytes]
  end

  def clients
    @clients ||= []
  end

  def hang_up!(server, thread)
    server&.close
    thread&.join(1)
    clients.each { |client| client.close rescue nil }
    clients.clear
  end

  def count_connects
    opens = 0
    allow(UNIXSocket).to receive(:new).and_wrap_original do |method, *args|
      opens += 1
      method.call(*args)
    end
    yield
    opens
  end

  it 'delivers the wake byte to a live worker' do
    server, thread, bytes = listen!(live_worker)

    expect(notifier.notify_all).to be true
    expect(bytes.pop).to eq(described_class::WAKE_BYTE)
  ensure
    hang_up!(server, thread)
  end

  it 'builds socket paths once' do
    paths = notifier.instance_variable_get(:@paths)
    expect(paths).to be_frozen
    expect(paths.size).to eq(total_workers)

    server, thread, = listen!(live_worker)
    5.times { notifier.notify_all }
    expect(notifier.instance_variable_get(:@paths)).to equal(paths)
  ensure
    hang_up!(server, thread)
  end

  it 'does not reconnect to workers already marked unreachable' do
    server, thread, bytes = listen!(1)
    notifier.notify_all
    bytes.pop

    opens = count_connects { 10.times { notifier.notify_all } }

    expect(opens).to eq(0)
    expect(Array.new(10) { bytes.pop }).to all(eq(described_class::WAKE_BYTE))
  ensure
    hang_up!(server, thread)
  end

  it 'keeps one connection per live worker' do
    server, thread, bytes = listen!(live_worker)

    opens = count_connects { 20.times { expect(notifier.notify_all).to be true } }

    expect(opens).to eq(total_workers)
    expect(Array.new(20) { bytes.pop }).to all(eq(described_class::WAKE_BYTE))
  ensure
    hang_up!(server, thread)
  end

  it 'reconnects when a worker restarts on the same socket' do
    server, thread, bytes = listen!(live_worker)
    notifier.notify_all
    bytes.pop
    hang_up!(server, thread)
    File.unlink(socket_path(live_worker))

    server, thread, bytes = listen!(live_worker)

    expect(notifier.notify_all).to be true
    expect(bytes.pop).to eq(described_class::WAKE_BYTE)
  ensure
    hang_up!(server, thread)
  end

  it 'closes cached connections' do
    server, thread, bytes = listen!(live_worker)
    notifier.notify_all
    bytes.pop
    sockets = notifier.instance_variable_get(:@sockets).compact

    notifier.close

    expect(sockets).to all(be_closed)
    expect(notifier.instance_variable_get(:@sockets).compact).to be_empty
  ensure
    hang_up!(server, thread)
  end

  it 'keeps a single connection when another thread published one first' do
    published, published_peer = UNIXSocket.pair
    loser, loser_peer = UNIXSocket.pair
    sockets = notifier.instance_variable_get(:@sockets)
    allow(UNIXSocket).to receive(:new) do
      sockets[live_worker - 1] = published
      loser
    end

    expect(notifier.send(:connect, live_worker - 1).equal?(published)).to be(true)
    expect(loser.closed?).to be(true)
    expect(sockets[live_worker - 1].equal?(published)).to be(true)

    notifier.close
    expect(published.closed?).to be(true)
  ensure
    [published, published_peer, loser, loser_peer].each { |socket| socket&.close unless socket&.closed? }
  end
end

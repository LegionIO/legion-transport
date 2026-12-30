# frozen_string_literal: true

require 'spec_helper'
require 'monitor'
require 'legion/transport/connection/recovery'

RSpec.describe Legion::Transport::Connection::Recovery, 'shared queue ownership' do
  it 'retains the declaration channel for automatic recovery after a forced replacement' do
    owner = double('declaration channel', deregister_queue: nil, register_queue: nil)
    consumer = double('consumer channel', deregister_queue: nil, register_queue: nil)
    declared = double('declaration', name: 'work', channel: owner, options: { durable: true })
    delivery = double('delivery', name: 'work', channel: consumer, options: { passive: true })
    record = double('record', name: 'work', server_named?: false, channel: owner)
    registry = double('registry', filtered_queues: [record], filtered_exchanges: [], filtered_queue_bindings: [], filtered_exchange_bindings: [])
    state = { channels: [consumer, owner], queues: [], exchanges: [] }
    recovery = described_class.new(sessions: [])

    recovery.send(:capture_registry, state: state, registry: registry, queues: [delivery, declared], exchanges: [])
    expect(state.fetch(:queues).first.fetch(:channel)).to equal(owner)

    expect(owner).to receive(:queue_declare).with('work', { durable: true }).and_return(double(queue: 'work'))
    expect(owner).to receive(:record_queue).with(declared)
    expect(consumer).not_to receive(:record_queue)
    expect(recovery.send(:restore_queue, queue: state.fetch(:queues).first)).to eq('work')
    expect(consumer).to have_received(:register_queue).with(delivery)
  end

  it 'keeps one owner per session and reopens a retired owner without duplicating its registry entries' do
    session = double('session', open?: true, next_channel_id: 8, before_recovery_attempt_starts: nil, recovering_from_network_failure?: true)
    owner = double('owner', number: 3, connection: session, open?: true)
    lock = Monitor.new
    channels = { 3 => owner }
    session.instance_variable_set(:@channel_mutex, lock)
    session.instance_variable_set(:@channels, channels)
    expect(session).to receive(:create_channel).once do
      expect(lock.mon_owned?).to be(true)
      owner
    end
    expect(described_class.binding_channel(session: session)).to equal(owner)
    allow(owner).to receive(:open?).and_return(true, false)
    expect(described_class.binding_channel(session: session)).to equal(owner)
    expect { described_class.binding_channel(session: session) }.to raise_error(IOError, /recovering/)
    channels.clear
    allow(session).to receive(:recovering_from_network_failure?).and_return(false)
    expect(owner).to receive(:id=).with(8).ordered
    expect(owner).to receive(:reset_continuations).ordered
    expect(owner).to receive(:open).ordered
    expect(described_class.binding_channel(session: session)).to equal(owner)
    allow(session).to receive(:open?).and_return(false)
    expect(described_class.binding_channel(session: session, reopen: false)).to equal(owner)
  end

  it 'retains the retired declaration owner when a forced capture precedes reactivation' do
    session = double('session')
    session.instance_variable_set(:@channel_mutex, Monitor.new)
    session.instance_variable_set(:@channels, {})
    owner = double('retired owner', number: 5, connection: session, consumers: {}, queues: {}, exchanges: {})
    owner.instance_variable_set(:@consumer_mutex, Monitor.new)
    session.instance_variable_set(:@legion_binding_channel, owner)

    snapshot = described_class.capture(sessions: [session])
    expect(snapshot.instance_variable_get(:@states).first.fetch(:channels)).to eq([owner])
    excluded = described_class.capture(sessions: [session], excluded_channels: [owner])
    expect(excluded.instance_variable_get(:@states)).to be_empty
  end

  it 'serializes the whole declaration and restores the publisher cache even if a binding fails' do
    session = double('session', open?: true)
    owner = double('owner', open?: true, connection: session)
    connection = Legion::Transport::Connection
    allow(connection).to receive(:lite_mode?).and_return(false)
    allow(described_class).to receive(:binding_channel).with(session: session).and_return(owner)
    cache = Legion::Transport::Exchange.instance_cache
    original = cache.value
    lock = Monitor.new
    expect(owner).to receive(:synchronize) { |&block| lock.synchronize(&block) }
    expect do
      connection.with_binding_channel(session: session) do |channel|
        expect(lock.mon_owned?).to be(true)
        expect(channel).to equal(owner)
        expect(cache.value).not_to equal(original)
        raise IOError, 'bind failed'
      end
    end.to raise_error(IOError, 'bind failed')
    expect(cache.value).to equal(original)
  end

  it 'keeps the per-worker channel of the temporary build' do
    previous = Thread.current[:legion_build_session]
    Thread.current[:legion_build_session] = true
    allow(Legion::Transport::Connection).to receive(:lite_mode?).and_return(false)
    expect(described_class).not_to receive(:binding_channel)

    Legion::Transport::Connection.with_binding_channel(building: true) { |channel| expect(channel).to be_nil }
  ensure
    Thread.current[:legion_build_session] = previous
  end

  it 'selects the owning exchange when a later publisher is still open during replacement' do
    owner = double('topology')
    worker = double('temporary publisher')
    first = double('declaration', name: 'events', channel: owner)
    first.instance_variable_set(:@options, { durable: true })
    other = double('ephemeral declaration', name: 'events', channel: worker)
    other.instance_variable_set(:@options, { passive: true })
    record = double('registry record', name: 'events', channel: owner, predeclared?: false, type: 'topic')
    registry = double('registry', filtered_queues: [], filtered_exchanges: [record], filtered_queue_bindings: [], filtered_exchange_bindings: [])
    state = { channels: [worker, owner], queues: [], exchanges: [] }
    recovery = described_class.new(sessions: [])
    recovery.send(:capture_registry, state: state, registry: registry, queues: [], exchanges: [first, other])
    expect(state[:exchanges].first).to include(channel: owner, options: { durable: true })
  end

  it 'uses the recorded declaration when the only wrappers are unowned inspection handles' do
    owner = double('owner')
    reader = double('inspection')
    queue = double('queue', name: 'tasks.dlx.queue', channel: reader, options: { no_declare: true })
    exchange = double('exchange', name: 'tasks.dlx', channel: reader)
    exchange.instance_variable_set(:@options, { no_declare: true })
    stored_queue = double('queue record', name: queue.name, channel: owner, server_named?: false, durable: true,
                                          exclusive: false, auto_delete: false, arguments: { 'x-queue-type' => 'classic' })
    stored_exchange = double('exchange record', name: exchange.name, channel: owner, predeclared?: false, type: 'fanout',
                                                durable: true, auto_delete: false, arguments: nil)
    registry = double('registry', filtered_queues: [stored_queue], filtered_exchanges: [stored_exchange],
                                  filtered_queue_bindings: [], filtered_exchange_bindings: [])
    state = { channels: [reader, owner], queues: [], exchanges: [] }
    described_class.new(sessions: []).send(:capture_registry, state: state, registry: registry, queues: [queue], exchanges: [exchange])
    expect(state[:queues].first).to include(channel: owner, options: { durable: true, exclusive: false, auto_delete: false,
                                                                    arguments: { 'x-queue-type' => 'classic' } })
    expect(state[:exchanges].first).to include(channel: owner, type: 'fanout', options: { durable: true, auto_delete: false, arguments: nil })
  end

  it 'restores the registered owner only for a matching declaration on the same session' do
    work = double('owned queue')
    source = double('owned exchange')
    registry = double('registry')
    session = double('session', topology_registry: registry)
    transient = double('publisher', connection: session)
    owner = double('owner', open?: true, queues: { 'work' => work }, exchanges: { 'events' => source })
    session.instance_variable_set(:@legion_binding_channel, owner)
    allow(registry).to receive_messages(queues: { 'work' => double(channel: transient) }, exchanges: { 'events' => double(channel: transient) })
    expect(registry).to receive(:record_queue).twice.with(work)
    expect(registry).to receive(:record_exchange).once.with(source)

    described_class.retain_declaration(channel: transient, queue: 'work')
    described_class.retain_declaration(channel: transient, exchange: 'events')
    described_class.retain_declaration(channel: transient, queue: 'other')
    allow(owner).to receive(:open?).and_return(false)
    described_class.retain_declaration(channel: transient, queue: 'work')
  end

  it 'records all successful dead-letter declarations on a channel that outlives provisioning' do
    allow(Legion::Transport::Connection).to receive(:lite_mode?).and_return(false)
    registry = double('registry')
    session = double('session', topology_registry: registry)
    owner = double('topology channel')
    temporary = double('temporary channel', connection: session, exchange_declare_without_recording_topology: true,
                                            queue_declare_without_recording_topology: true)
    allow(described_class).to receive(:binding_channel).with(session: session, reopen: false).and_return(owner)
    expect(temporary).to receive(:queue_bind_without_recording_topology).with('tenant.dlx.queue', 'tenant.dlx', routing_key: '#').and_return(true)
    expect(registry).to receive(:record_exchange_with).with(owner, 'tenant.dlx', 'fanout', true, false, nil)
    expect(registry).to receive(:record_queue_with).with(owner, 'tenant.dlx.queue', false, true, false, false, { 'x-queue-type' => 'classic' })
    expect(described_class).to receive(:retain_binding).with(channel: owner, source: 'tenant.dlx', destination: 'tenant.dlx.queue',
                                                             options: { routing_key: '#' })
    expect(Legion::Transport::Queue.allocate.declare_dlx('tenant.dlx', temporary)).to be(true)
  end

  it 'does not retain a rejected dead-letter binding' do
    allow(Legion::Transport::Connection).to receive(:lite_mode?).and_return(false)
    session = double('session', topology_registry: double('registry'))
    temporary = double('temporary channel', connection: session, exchange_declare_without_recording_topology: true,
                                            queue_declare_without_recording_topology: true)
    allow(temporary).to receive(:queue_bind_without_recording_topology).and_raise(IOError, 'unavailable')
    expect(described_class).not_to receive(:binding_channel)
    expect { Legion::Transport::Queue.allocate.declare_dlx('fixture.dlx', temporary) }.to raise_error(IOError, 'unavailable')
  end
end

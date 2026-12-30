# frozen_string_literal: true

require_relative 'tenant_topology'
require_relative 'tenant_migration'

module Legion
  module Transport
    class Queue < Legion::Transport::CONNECTOR::Queue
      include Legion::Transport::Common

      attr_reader :tenant_id

      def initialize(queue = nil, options = {}, **kwargs)
        options = options.merge(kwargs) unless kwargs.empty?
        @options = options.dup
        @explicit_channel = @options.delete(:channel)
        @channel = @explicit_channel if @explicit_channel
        @tenant_id = Legion::Transport::TenantTopology.resolve_tenant_id(tenant_id: @options.delete(:tenant_id))
        @queue_name_arg = queue || queue_name
        name = Legion::Transport::TenantTopology.queue_name(@queue_name_arg, tenant_id: @tenant_id)
        merged = options_builder(default_options, queue_options, @options)
        merged[:arguments] = (merged[:arguments] || {}).to_h { |key, value| [key.to_sym, value] }
        dlx_name = merged[:arguments][:'x-dead-letter-exchange']
        if dlx_name
          merged[:arguments][:'x-dead-letter-exchange'] =
            Legion::Transport::TenantTopology.exchange_name(dlx_name, tenant_id: @tenant_id)
        else
          merged[:arguments].delete(:'x-dead-letter-exchange')
        end
        ensure_dlx(merged_options: merged)
        result = super(channel, name, merged)
        Legion::Transport::Connection::Recovery.retain_declaration(channel: channel, queue: name)
        Legion::Transport::TenantMigration.register_queue(tenant_id: @tenant_id, name: @queue_name_arg,
                                                          options: merged, source_dlx: dlx_name)
        result
      rescue Legion::Transport::CONNECTOR::PreconditionFailed => e
        handle_exception(e, level: :warn, handled: false, operation: 'transport.queue.initialize', queue: name,
                         detail: 'Declaration failed; existing queue and messages were preserved. Reconcile broker options explicitly.')
        safely_close_channel(@channel) unless @explicit_channel
        raise
      end

      def with_binding_queue(session: channel.connection, **)
        return yield(self) if Legion::Transport::Connection.lite_mode? || passive? || options.values_at(:passive, :no_declare, :exclusive).any?

        Legion::Transport::Connection.with_binding_channel(session: session) do |owner|
          declaration = owner.equal?(channel) ? self : self.class.new(@queue_name_arg, @options.merge(channel: owner, tenant_id: tenant_id))
          unless declaration.channel.equal?(owner) && declaration.name == name && declaration.tenant_id == tenant_id
            raise IOError, 'subscription declaration ownership changed'
          end

          yield(declaration)
        end
      end

      def bind(exchange, options = {})
        name = exchange.respond_to?(:name) ? exchange.name : exchange
        scoped_name = Legion::Transport::TenantTopology.exchange_name(name, tenant_id: @tenant_id)
        result = super(scoped_name, options)
        Legion::Transport::Connection::Recovery.retain_binding(channel: channel, source: scoped_name, destination: self.name, options: options)
        declaration = channel.exchanges[scoped_name] if channel.respond_to?(:exchanges)
        Legion::Transport::TenantMigration.register_binding(tenant_id: @tenant_id, name: @queue_name_arg,
                                                            exchange: declaration || exchange, options: options)
        result
      end

      def unbind(exchange, options = {})
        name = exchange.respond_to?(:name) ? exchange.name : exchange
        result = super(Legion::Transport::TenantTopology.exchange_name(name, tenant_id: @tenant_id), options)
        Legion::Transport::TenantMigration.register_binding(tenant_id: @tenant_id, name: @queue_name_arg,
                                                            exchange: exchange, options: options, remove: true)
        result
      end

      def default_options
        hash = Concurrent::Hash.new
        hash[:manual_ack] = true
        hash[:durable] = true
        hash[:exclusive] = false
        hash[:block] = false
        hash[:auto_delete] = false
        is_passive = passive?
        hash[:passive] = is_passive
        if is_passive
          hash[:arguments] = {}
        else
          args = { 'x-queue-type': 'quorum' }
          args[:'x-dead-letter-exchange'] = dlx_exchange_name if dlx_enabled
          hash[:arguments] = args
        end
        hash
      end

      def passive?
        return false unless credential_scoping_enabled?
        return false unless defined?(Legion::Identity::Process)
        return true  if bootstrap_phase?
        return false if topology_mode?
        return false if own_queue?

        true
      end

      def own_queue?
        return false unless defined?(Legion::Identity::Process) && Legion::Identity::Process.resolved?

        prefix = Legion::Identity::Process.queue_prefix
        return false if prefix.nil? || prefix.empty?

        @queue_name_arg.to_s.start_with?(prefix) ||
          @queue_name_arg.to_s.start_with?(Legion::Transport::TenantTopology.queue_name(prefix, tenant_id: @tenant_id))
      end

      def queue_options
        Concurrent::Hash.new
      end

      def dlx_enabled
        true
      end

      def dlx_exchange_name
        "#{derive_segments.join('.')}.dlx"
      end

      def ensure_dlx(merged_options:, **)
        return if merged_options[:passive] || merged_options[:no_declare]
        return if credential_scoping_enabled? && (bootstrap_phase? || !topology_mode?)

        arguments = merged_options[:arguments] || {}
        dlx_name = arguments[:'x-dead-letter-exchange'] || arguments['x-dead-letter-exchange']
        return if dlx_name.nil? || dlx_name.empty?

        session = if @explicit_channel.respond_to?(:connection)
                    @explicit_channel.connection
                  else
                    Legion::Transport::Connection.session
                  end
        raise IOError, "Cannot provision required DLX #{dlx_name}: transport session is not open" unless session&.open?
        return if dlx_recorded?(session: session, name: dlx_name)

        dlx_ch = session.create_channel
        declare_dlx(dlx_name, dlx_ch)
      rescue StandardError => e
        handle_exception(e, level: :warn, handled: false, operation: 'transport.queue.ensure_dlx', dlx: dlx_name,
                         detail: 'Required dead-letter topology is unavailable; source queue was not declared.')
        raise
      ensure
        safely_close_channel(dlx_ch)
      end

      def declare_dlx(dlx_name, dlx_channel)
        name = "#{dlx_name}.queue"
        arguments = { 'x-queue-type' => 'classic' }
        dlx_channel.exchange_declare_without_recording_topology(dlx_name, 'fanout', durable: true, auto_delete: false)
        dlx_channel.queue_declare_without_recording_topology(name, durable: true, auto_delete: false, arguments: arguments)
        return dlx_channel.queue_bind(name, dlx_name, routing_key: '#') if Legion::Transport::Connection.lite_mode?

        # The provisioning channel closes immediately. Record the complete,
        # successful declaration together on an owner that can replay it.
        result = dlx_channel.queue_bind_without_recording_topology(name, dlx_name, routing_key: '#')
        raise IOError, 'dead-letter binding not confirmed' unless result

        owner = Legion::Transport::Connection::Recovery.binding_channel(session: dlx_channel.connection, reopen: false)
        registry = dlx_channel.connection.topology_registry
        registry.record_exchange_with(owner, dlx_name, 'fanout', true, false, nil)
        registry.record_queue_with(owner, name, false, true, false, false, arguments)
        Legion::Transport::Connection::Recovery.retain_binding(channel: owner, source: dlx_name, destination: name, options: { routing_key: '#' })
        result
      end

      def queue_name
        "#{derive_segments.join('.')}.#{derive_leaf}"
      end

      def delete(options = {})
        super
        true
      rescue Legion::Transport::CONNECTOR::PreconditionFailed => e
        handle_exception(e, level: :warn, handled: true, operation: 'transport.queue.delete')
        false
      end

      def acknowledge(delivery_tag)
        channel.acknowledge(delivery_tag)
      end

      def reject(delivery_tag, requeue: false)
        channel.reject(delivery_tag, requeue)
      end

      def nack_or_dlq(delivery_tag, retry_count: 0, threshold: 2)
        if retry_count < threshold
          reject(delivery_tag, requeue: true)
        else
          reject(delivery_tag, requeue: false)
        end
      end

      private

      def dlx_recorded?(session:, name:, **)
        return false if Legion::Transport::Connection.lite_mode?

        owner = session.instance_variable_get(:@legion_binding_channel)
        registry = session.topology_registry
        return false unless owner && registry.exchanges[name]&.channel.equal?(owner) && registry.queues["#{name}.queue"]&.channel.equal?(owner)

        registry.queue_bindings.any? do |binding|
          binding.channel.equal?(owner) && binding.source == name && binding.destination == "#{name}.queue" && binding.routing_key == '#'
        end
      end

      def credential_scoping_enabled?
        Legion::Settings.dig(:crypt, :vault, :dynamic_rmq_creds) == true
      end

      def bootstrap_phase?
        return false unless defined?(Legion::Identity::Process)

        !Legion::Identity::Process.resolved? && credential_scoping_enabled?
      end

      def topology_mode?
        return true unless defined?(Legion::Mode)

        Legion::Mode.infra? || (Legion::Mode.respond_to?(:worker?) && Legion::Mode.worker?)
      end

      def safely_close_channel(tmp_channel)
        tmp_channel&.close if tmp_channel&.open?
      rescue StandardError => e
        handle_exception(e, level: :warn, handled: true, operation: 'transport.queue.close_channel')
      end
    end
  end
end

require_relative 'queues/node'
require_relative 'queues/node_status'
require_relative 'queues/task_log'
require_relative 'queues/task_update'
require_relative 'queues/agent'
require_relative 'queues/region_outbound'

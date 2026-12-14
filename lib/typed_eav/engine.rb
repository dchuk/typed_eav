# frozen_string_literal: true

module TypedEAV
  class Engine < ::Rails::Engine
    isolate_namespace TypedEAV

    initializer "typed_eav.autoload" do
      require_relative "field/typed_storage"
      require_relative "config"
      require_relative "registry"
      # Eager-loaded (not autoloaded) — transactional versioning registers its
      # Value callbacks at engine boot, before any model reference triggers
      # autoload. Keeping the dispatcher loaded early gives public and
      # generic observers one stable broker instance.
      require_relative "event_dispatcher"
    end

    # Make `has_typed_eav` available on all ActiveRecord models
    initializer "typed_eav.active_record" do
      ActiveSupport.on_load(:active_record) do
        include TypedEAV::HasTypedEAV
      end
    end

    # Transactional versioning callback registration.
    #
    # CONDITIONAL on TypedEAV.config.versioning. When false (the default
    # for apps that don't enable versioning), no Value callback is registered:
    # zero transactional callback overhead.
    # dispatch overhead, zero config reads on the hot path. This is the
    # locked CONTEXT contract — line 17 says "zero overhead for apps that
    # don't use versioning", which means literally no callable, not "callable
    # that early-returns".
    #
    # We use `config.after_initialize` rather than a Rails `initializer` block
    # because we need to consult host-set config values. The host's
    # `config/initializers/typed_eav.rb` runs AFTER all engine initializers
    # but BEFORE `config.after_initialize`. By the time this block fires,
    # `TypedEAV.config.versioning` reflects the host's chosen value (or the
    # default `false` if the host never touched it).
    #
    # Trade-off (documented in 04-02-PLAN §Plan-time decisions §6): apps
    # that toggle `c.versioning = true` at runtime AFTER `after_initialize`
    # has fired (e.g., a Rails console session that monkey-patches Config,
    # or a feature-flag flip mid-process) will NOT get versioning until
    # process restart. Runtime toggle is not a documented use case — adding
    # a register/deregister API is out of scope for boot-latched versioning. The Risk §1
    # late-toggle concern from RESEARCH is acceptably narrowed by this
    # trade-off.
    #
    # Version rows are written in the source transaction. Public and generic
    # observer ordering remains owned by EventDispatcher after commit.
    #
    # Why a one-line callable to a class method (not inline registration):
    # `TypedEAV::Versioning.register_if_enabled` is the testable seam. The
    # callback-chain regression spec and the zero-overhead verification spec
    # cannot reboot the Rails
    # process inside RSpec — but they CAN call the helper directly against
    # a fresh internals array to exercise both branches (versioning on/off)
    # in-process. Inlining the `if` here would force tests to either reboot
    # the engine or use brittle private-block extraction.
    config.after_initialize do
      TypedEAV::Versioning.register_if_enabled
    end

    # Phase 05 Active Storage soft-detect (Gating Decision 1).
    #
    # Mirrors the acts_as_tenant precedent (Config::DEFAULT_SCOPE_RESOLVER
    # in lib/typed_eav/config.rb lines 49-53): the gem detects without
    # requiring. When ActiveStorage::Blob is not defined at this point in
    # boot, has_one_attached is NOT registered on TypedEAV::Value — apps
    # that don't use Image/File field types pay zero overhead, AND the
    # gemspec stays free of an activestorage hard-dependency.
    #
    # When AS is loaded (on supported Rails versions with the rails meta-gem, or an
    # explicit `gem 'activestorage'` line), TypedEAV::Value gains a
    # single :attachment has_one_attached association that covers BOTH
    # Field::Image and Field::File typed Values. The Image vs File
    # distinction at runtime is `value.field.is_a?(Field::Image)` (used
    # by the on_image_attached dispatcher on TypedEAV::Value); the blob's
    # content_type is the source of truth for image-vs-other-file at
    # render time.
    #
    # Why a single shared association (not :image_attachment +
    # :file_attachment): TypedEAV::Value is a monolithic table — every
    # Value row gets every association declared on the class. Two
    # associations would double the AR association overhead on every
    # Value row (Text, Integer, etc.), even when no attachment is in
    # play. RESEARCH §Risk 3 documents this rationale.
    #
    # This `to_prepare` hook is independent of transactional versioning; it
    # only handles Active Storage association setup. Using `config.to_prepare`
    # runs once at boot (in all environments, after Zeitwerk sets up autoloads
    # and ActiveStorage::Engine mixes its macros into ActiveRecord::Base) and
    # again on every code reload in development so a freshly autoloaded
    # `TypedEAV::Value` class automatically regains `has_one_attached :attachment`.
    #
    # Why a one-line callable to a class method (testable seam): the
    # active_storage_soft_detect_spec can exercise both branches in-process
    # by calling `Engine.register_attachment_associations!` directly with
    # whatever `::ActiveStorage` or `TypedEAV::Value` state it needs to test.
    # Pattern matches `Versioning.register_if_enabled`.
    config.to_prepare do
      TypedEAV::Engine.register_attachment_associations!
    end

    # Conditionally register the `:attachment` `has_one_attached` association
    # on `TypedEAV::Value`. Idempotent per loaded `TypedEAV::Value` class —
    # safe to call multiple times and across Rails code reloads.
    #
    # Instead of latching an engine-level ivar (which goes stale when Zeitwerk
    # unloads and reloads `TypedEAV::Value` while `TypedEAV::Engine` stays in
    # memory), this inspects `TypedEAV::Value.reflect_on_attachment(:attachment)`
    # directly. A freshly reloaded `TypedEAV::Value` class has no reflection
    # yet and receives `has_one_attached :attachment`; repeated calls against
    # the same class short-circuit without duplicating associations or
    # Active Storage callbacks.
    #
    # Returns `true` when registration runs, `false` when Active Storage is
    # unloaded, Active Storage's Active Record macros are not available on
    # `TypedEAV::Value`, or `:attachment` is already registered on the current
    # `TypedEAV::Value` class.
    def self.register_attachment_associations!
      return false unless defined?(::ActiveStorage::Blob)
      return false unless TypedEAV::Value.respond_to?(:has_one_attached) &&
                          TypedEAV::Value.respond_to?(:reflect_on_attachment)
      return false if TypedEAV::Value.reflect_on_attachment(:attachment)

      TypedEAV::Value.has_one_attached :attachment
      true
    end
  end
end

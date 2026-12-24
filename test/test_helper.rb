# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/hybrid_load"

module HybridLoadTestCleanup
  def teardown
    %i[HybridLoadUser HybridLoadBilling HybridLoadAdmin HybridLoadTopLevelUser HybridLoadCustomRoot HybridLoadCollapsedUser HybridLoadReloadable HybridLoadShared HybridLoadA HybridLoadB HybridLoadLazy HybridLoadCallback HybridLoadCallbackTargeted HybridLoadParent HybridLoadChild HybridLoadConcurrent HybridLoadRailsProbe HybridLoadCircularA HybridLoadCircularB HybridLoadFailed HybridLoadSetupAgain HybridLoadOverlap HybridLoadMissingDefinition HybridLoadOther HybridLoadPreexisting HybridLoadPreexistingChild HybridLoadRelativeA HybridLoadRelativeB HybridLoadEagerKept HybridLoadEagerExcluded HybridLoadRequireHook Excluded].each do |name|
      Object.send(:remove_const, name) if Object.const_defined?(name, false)
    end
    super
  end
end

# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/hybrid_load"

module HybridLoadTestCleanup
  def teardown
    %i[HybridLoadUser HybridLoadBilling HybridLoadAdmin HybridLoadReloadable HybridLoadShared HybridLoadA HybridLoadB HybridLoadLazy HybridLoadCallback HybridLoadParent HybridLoadChild HybridLoadConcurrent HybridLoadRailsProbe HybridLoadCircularA HybridLoadCircularB HybridLoadFailed NoSuchConstant].each do |name|
      Object.send(:remove_const, name) if Object.const_defined?(name, false)
    end
    super
  end
end

# frozen_string_literal: true

#
# Fluentd Kubernetes Metadata Filter Plugin - Enrich Fluentd events with
# Kubernetes metadata
#
# Copyright 2015 Red Hat, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#   http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#

require_relative '../helper'

class KubernetesMetadataCacheStrategyMock
  include KubernetesMetadata::CacheStrategy

  attr_accessor :stats, :cache, :id_cache, :namespace_cache, :failed_pod_lookups, :failed_namespace_lookups,
                :allow_orphans, :skip_namespace_metadata

  def initialize
    @stats = KubernetesMetadata::Stats.new
    @cache = LruRedux::TTL::ThreadSafeCache.new(100, 3600, true)
    @id_cache = LruRedux::TTL::ThreadSafeCache.new(100, 3600, true)
    @namespace_cache = LruRedux::TTL::ThreadSafeCache.new(100, 3600, true)
    @orphaned_namespace_name = '.orphaned'
    @orphaned_namespace_id = 'orphaned'
  end

  def fetch_pod_metadata(_namespace_name, _pod_name)
    {}
  end

  def fetch_namespace_metadata(_namespace_name)
    {}
  end

  def log
    logger = {}

    def logger.on_trace # rubocop:disable Naming/PredicateMethod
      true
    end

    def logger.trace(message)
    end

    logger
  end
end

class TestCacheStrategy < Minitest::Spec
  before do
    @strategy = KubernetesMetadataCacheStrategyMock.new
    @cache_key = 'some_long_container_id'
    @namespace_name = 'some_namespace_name'
    @namespace_uuid = 'some_namespace_uuid'
    @pod_name = 'some_pod_name'
    @pod_uuid = 'some_pod_uuid'
    @time = Time.now
    @pod_meta = { 'pod_id' => @pod_uuid, 'labels' => { 'meta' => 'pod' } }
    @namespace_meta = { 'namespace_id' => @namespace_uuid, 'creation_timestamp' => @time.to_s }
  end

  it 'when cached metadata is found' do
    exp = @pod_meta.merge(@namespace_meta)
    exp.delete('creation_timestamp')
    @strategy.id_cache[@cache_key] = { pod_id: @pod_uuid, namespace_id: @namespace_uuid }
    @strategy.cache[@pod_uuid] = @pod_meta
    @strategy.namespace_cache[@namespace_uuid] = @namespace_meta

    assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
  end

  it 'when previously processed record for pod but metadata is not cached and can not be fetched' do
    exp = { 'pod_id' => @pod_uuid, 'namespace_id' => @namespace_uuid }
    @strategy.id_cache[@cache_key] = { pod_id: @pod_uuid, namespace_id: @namespace_uuid }
    @strategy.stub(:fetch_pod_metadata, {}) do
      @strategy.stub(:fetch_namespace_metadata, nil) do
        assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
      end
    end
  end

  it 'when metadata is not cached and is fetched' do
    exp = @pod_meta.merge(@namespace_meta)
    exp.delete('creation_timestamp')
    @strategy.stub(:fetch_pod_metadata, @pod_meta) do
      @strategy.stub(:fetch_namespace_metadata, @namespace_meta) do
        assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
        assert(@strategy.id_cache.key?(@cache_key))
      end
    end
  end

  it 'when metadata is not cached and pod is deleted and namespace metadata is fetched' do
    # this is the case for a record from a deleted pod where no other
    # records were read.  using the container hash since that is all
    # we ever will have and should allow us to process all the deleted
    # pod records
    exp = { 'pod_id' => @cache_key, 'namespace_id' => @namespace_uuid }
    @strategy.stub(:fetch_pod_metadata, {}) do
      @strategy.stub(:fetch_namespace_metadata, @namespace_meta) do
        assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
        assert(@strategy.id_cache.key?(@cache_key))
      end
    end
  end

  it 'when the first pod lookup failed and a later one succeeds' do
    # a transient API error on the first lookup must not make every later
    # record of the container fetch the pod again
    exp = @pod_meta.merge(@namespace_meta)
    exp.delete('creation_timestamp')
    calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      next {} if calls == 1

      @strategy.cache[@pod_uuid] = @pod_meta
    end
    @strategy.namespace_cache[@namespace_uuid] = @namespace_meta
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      @strategy.stub(:fetch_namespace_metadata, @namespace_meta) do
        assert_equal({ 'pod_id' => @cache_key, 'namespace_id' => @namespace_uuid },
                     @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
        3.times do
          assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
        end
      end
    end

    assert_equal(2, calls)
    assert_equal(@pod_uuid, @strategy.id_cache[@cache_key][:pod_id])
  end

  it 'when the pod UID was found earlier and a later lookup finds another pod with the same name' do
    # a replaced pod or a stale API server answer is not the pod of this container
    other_meta = { 'pod_id' => 'other_pod_uuid', 'labels' => { 'meta' => 'other' } }
    exp = other_meta.merge(@namespace_meta)
    exp.delete('creation_timestamp')
    calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      other_meta
    end
    @strategy.id_cache[@cache_key] = { pod_id: @pod_uuid, namespace_id: @namespace_uuid }
    @strategy.namespace_cache[@namespace_uuid] = @namespace_meta
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      2.times do
        assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
      end
    end

    assert_equal(2, calls)
    assert_equal({ pod_id: @pod_uuid, namespace_id: @namespace_uuid }, @strategy.id_cache[@cache_key])
  end

  it 'when the key is the pod UID and a later lookup finds another pod with the same name' do
    # with /var/log/pods tags the key is the UID of the pod that wrote the log
    other_meta = { 'pod_id' => 'other_pod_uuid', 'labels' => { 'meta' => 'other' } }
    calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      next {} if calls == 1

      other_meta
    end
    @strategy.namespace_cache[@namespace_uuid] = @namespace_meta
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      @strategy.stub(:fetch_namespace_metadata, @namespace_meta) do
        assert_equal({ 'pod_id' => @pod_uuid, 'namespace_id' => @namespace_uuid },
                     @strategy.get_pod_metadata(@pod_uuid, 'namespace', 'pod', @time, {}, key_is_pod_id: true))
        2.times do
          @strategy.get_pod_metadata(@pod_uuid, 'namespace', 'pod', @time, {}, key_is_pod_id: true)
        end
      end
    end

    assert_equal(3, calls)
    assert_equal({ pod_id: @pod_uuid, namespace_id: @namespace_uuid }, @strategy.id_cache[@pod_uuid])
  end

  it 'when the record is older than the namespace and a later lookup finds the pod' do
    # the pod belongs to a namespace that was recreated with the same name
    calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      next {} if calls == 1

      @strategy.cache[@pod_uuid] = @pod_meta
    end
    @strategy.namespace_cache[@namespace_uuid] = @namespace_meta
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      @strategy.stub(:fetch_namespace_metadata, @namespace_meta) do
        assert_equal({ 'namespace_id' => @namespace_uuid },
                     @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time - 86_400, {}))
        @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time - 86_400, {})
      end
    end

    assert_equal(2, calls)
    assert_equal({ pod_id: nil, namespace_id: @namespace_uuid }, @strategy.id_cache[@cache_key])
  end

  it 'when the first pod lookup failed and a later one succeeds with skip_namespace_metadata' do
    @strategy.skip_namespace_metadata = true
    calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      next {} if calls == 1

      @strategy.cache[@pod_uuid] = @pod_meta
    end
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      assert_equal({}, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
      3.times do
        assert_equal(@pod_meta, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
      end
    end

    assert_equal(2, calls)
    assert_equal({ pod_id: @pod_uuid }, @strategy.id_cache[@cache_key])
  end

  it 'when the pod lookup keeps failing for a container ID key with skip_namespace_metadata' do
    # a container ID is not a pod UID, so it must not end up as pod_id
    @strategy.skip_namespace_metadata = true
    calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      {}
    end
    results = @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      Array.new(3) { @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}) }
    end

    assert_equal(3, calls)
    results.each { |metadata| refute(metadata.key?('pod_id'), metadata.inspect) }
  end

  it 'when the key is the pod UID and the first lookup failed with skip_namespace_metadata' do
    # with /var/log/pods tags only the UID from the tag stands for the pod
    @strategy.skip_namespace_metadata = true
    other_meta = { 'pod_id' => 'other_pod_uuid', 'labels' => { 'meta' => 'other' } }
    calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      next {} if calls == 1

      other_meta
    end
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      3.times do
        @strategy.get_pod_metadata(@pod_uuid, 'namespace', 'pod', @time, {}, key_is_pod_id: true)
      end
    end

    assert_equal(3, calls)
    assert_equal({ pod_id: @pod_uuid }, @strategy.id_cache[@pod_uuid])
  end

  it 'when the pod lookup keeps failing within the retry interval' do
    # the remaining lines of a deleted pod's log must not call the API one by one
    @strategy.failed_pod_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    calls = 0
    found = false
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      next {} unless found

      @strategy.cache[@pod_uuid] = @pod_meta
    end
    exp = @pod_meta.merge(@namespace_meta)
    exp.delete('creation_timestamp')
    @strategy.namespace_cache[@namespace_uuid] = @namespace_meta
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      @strategy.stub(:fetch_namespace_metadata, @namespace_meta) do
        3.times do
          assert_equal({ 'pod_id' => @cache_key, 'namespace_id' => @namespace_uuid },
                       @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
        end

        assert_equal(1, calls)
        assert_equal(2, @strategy.stats[:pod_lookup_skipped])
        found = true

        Fluent::Clock.freeze(Fluent::Clock.now + 11) do
          assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
        end
      end
    end

    assert_equal(2, calls)
  end

  it 'when the pod lookup keeps failing within the retry interval with skip_namespace_metadata' do
    @strategy.skip_namespace_metadata = true
    @strategy.failed_pod_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      {}
    end
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      3.times do
        assert_equal({}, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
      end
    end

    assert_equal(1, calls)
  end

  it 'when neither the pod nor the namespace is found within the retry interval' do
    # nothing goes to the id cache, so each record takes the first lookup path
    @strategy.failed_pod_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      {}
    end
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      @strategy.stub(:fetch_namespace_metadata, {}) do
        3.times do
          assert_empty(@strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
        end
      end
    end

    assert_equal(1, calls)
  end

  it 'when the pod lookup failed for another container of a pod with the same name' do
    # a recreated StatefulSet pod keeps the name of the old pod
    @strategy.failed_pod_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    exp = @pod_meta.merge(@namespace_meta)
    exp.delete('creation_timestamp')
    calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      next {} if calls == 1

      @strategy.cache[@pod_uuid] = @pod_meta
    end
    @strategy.namespace_cache[@namespace_uuid] = @namespace_meta
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      @strategy.stub(:fetch_namespace_metadata, @namespace_meta) do
        @strategy.get_pod_metadata('old_container_id', 'namespace', 'pod', @time, {})

        assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
      end
    end

    assert_equal(2, calls)
  end

  it 'when the pod lookup fails for a key that is not a string or is blank' do
    # docker.container_id or the pod UID in a tag can be nil or empty for
    # logs of different pods
    @strategy.failed_pod_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      {}
    end
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      @strategy.stub(:fetch_namespace_metadata, {}) do
        [nil, '', ' ', false, true, 0].each do |key|
          2.times { @strategy.get_pod_metadata(key, 'namespace', 'pod', @time, {}) }
        end
      end
    end

    assert_equal(12, calls)
  end

  it 'when the pod lookup fails for a key with an invalid byte sequence' do
    @strategy.failed_pod_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      {}
    end
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      @strategy.stub(:fetch_namespace_metadata, {}) do
        2.times { @strategy.get_pod_metadata((+"\xFF").force_encoding('UTF-8'), 'namespace', 'pod', @time, {}) }
      end
    end

    assert_equal(1, calls)
  end

  it 'when a failure is read just before its time and another one fails after it' do
    # the expired failure goes first, not the one that is still waiting
    @strategy.failed_pod_lookups = KubernetesMetadata::FailedLookups.new(2, 10)
    calls = []
    fetch_pod = lambda do |_namespace_name, pod_name|
      calls << pod_name
      pod_name == 'a' && calls.size > 3 ? { 'pod_id' => 'pod-a' } : {}
    end
    clock = Fluent::Clock.now
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      @strategy.stub(:fetch_namespace_metadata, {}) do
        [[0, 'a'], [4, 'b'], [9, 'a'], [11, 'c'], [12, 'b'], [13, 'a'], [14, 'c'], [15, 'b']].each do |sec, key|
          Fluent::Clock.freeze(clock + sec) { @strategy.get_pod_metadata(key, 'namespace', key, @time, {}) }
        end
      end
    end

    assert_equal(['a', 'b', 'c', 'a', 'b'], calls)
  end

  it 'evicts the oldest failure when every entry is still waiting' do
    failures = KubernetesMetadata::FailedLookups.new(2, 10)
    Fluent::Clock.freeze do
      failures.add('a')
      failures.add('b')

      assert_includes(failures, 'a')

      failures.add('c')

      refute_includes(failures, 'a')
      assert_includes(failures, 'b')
      assert_includes(failures, 'c')
    end
  end

  it 'when neither the pod nor the namespace is found within the namespace retry interval' do
    # the remaining lines of the logs in a deleted namespace
    @strategy.failed_pod_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    @strategy.failed_namespace_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    calls = 0
    fetch_namespace = lambda do |_namespace_name|
      calls += 1
      {}
    end
    @strategy.stub(:fetch_pod_metadata, {}) do
      @strategy.stub(:fetch_namespace_metadata, fetch_namespace) do
        3.times do
          assert_empty(@strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
        end

        assert_equal(1, calls)
        assert_equal(2, @strategy.stats[:namespace_lookup_skipped])

        Fluent::Clock.freeze(Fluent::Clock.now + 11) do
          @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {})
        end
      end
    end

    assert_equal(2, calls)
  end

  it 'when the pod is found but the namespace lookup keeps failing' do
    @strategy.failed_namespace_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    calls = 0
    fetch_namespace = lambda do |_namespace_name|
      calls += 1
      {}
    end
    pod_calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      pod_calls += 1
      @pod_meta
    end
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      @strategy.stub(:fetch_namespace_metadata, fetch_namespace) do
        3.times { @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}) }
      end
    end

    assert_equal(1, calls)
    assert_equal(1, pod_calls)
  end

  it 'when the namespace lookup failed for the same key in another namespace' do
    @strategy.failed_namespace_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    looked_up = []
    fetch_namespace = lambda do |namespace_name|
      looked_up << namespace_name
      namespace_name == 'gone' ? {} : @namespace_meta
    end
    @strategy.stub(:fetch_pod_metadata, @pod_meta) do
      @strategy.stub(:fetch_namespace_metadata, fetch_namespace) do
        @strategy.get_pod_metadata(@cache_key, 'gone', 'pod', @time, {})
        @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {})
      end
    end

    assert_equal(['gone', 'namespace'], looked_up)
  end

  it 'when the strings of a remembered namespace failure are changed later' do
    @strategy.failed_namespace_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    calls = 0
    fetch_namespace = lambda do |_namespace_name|
      calls += 1
      {}
    end
    key = @cache_key.dup
    namespace = +'namespace'
    @strategy.stub(:fetch_pod_metadata, @pod_meta) do
      @strategy.stub(:fetch_namespace_metadata, fetch_namespace) do
        @strategy.get_pod_metadata(key, namespace, 'pod', @time, {})
        key.slice!(0, 12)
        namespace.replace('other')
        @strategy.get_pod_metadata(@cache_key.dup, 'namespace', 'pod', @time, {})
      end
    end

    assert_equal(1, calls)
  end

  it 'when the namespace failure expires between the pod and the namespace lookups' do
    # one check decides both, so the namespace is not looked up for a skipped pod
    failures = KubernetesMetadata::FailedLookups.new(100, 10)
    checks = 0
    failures.define_singleton_method(:include?) { |_key| (checks += 1) == 1 }
    @strategy.failed_namespace_lookups = failures
    calls = 0
    count = lambda do |metadata|
      lambda do |*|
        calls += 1
        metadata
      end
    end
    @strategy.stub(:fetch_pod_metadata, count.call(@pod_meta)) do
      @strategy.stub(:fetch_namespace_metadata, count.call(@namespace_meta)) do
        @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {})
      end
    end

    assert_equal(0, calls)
  end

  it 'when the namespace lookup failed for another pod in the namespace' do
    # a transient failure for one pod must not hold back the others
    @strategy.failed_namespace_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    exp = @pod_meta.merge(@namespace_meta)
    exp.delete('creation_timestamp')
    calls = 0
    fetch_namespace = lambda do |_namespace_name|
      calls += 1
      calls == 1 ? {} : @namespace_meta
    end
    @strategy.stub(:fetch_pod_metadata, @pod_meta) do
      @strategy.stub(:fetch_namespace_metadata, fetch_namespace) do
        @strategy.get_pod_metadata('other_container_id', 'namespace', 'other_pod', @time, {})

        assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
      end
    end

    assert_equal(2, calls)
  end

  it 'when the namespace lookup keeps failing for a container in the id cache' do
    @strategy.failed_namespace_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    @strategy.id_cache[@cache_key] = { pod_id: @pod_uuid, namespace_id: @namespace_uuid }
    @strategy.cache[@pod_uuid] = @pod_meta
    exp = @pod_meta.merge('namespace_id' => @namespace_uuid)
    calls = 0
    fetch_namespace = lambda do |_namespace_name|
      calls += 1
      {}
    end
    @strategy.stub(:fetch_namespace_metadata, fetch_namespace) do
      3.times do
        assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
      end
    end

    assert_equal(1, calls)
  end

  it 'when the pod is found on the first lookup with skip_namespace_metadata' do
    @strategy.skip_namespace_metadata = true

    @strategy.stub(:fetch_pod_metadata, @pod_meta) do
      assert_equal(@pod_meta, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {}))
    end

    assert_equal({ pod_id: @pod_uuid }, @strategy.id_cache[@cache_key])
  end

  it 'when metadata is not cached and pod is deleted and namespace is for a different namespace with the same name' do
    # this is the case for a record from a deleted pod from a deleted namespace
    # where new namespace was created with the same name
    exp = { 'namespace_id' => @namespace_uuid }
    @strategy.stub(:fetch_pod_metadata, {}) do
      @strategy.stub(:fetch_namespace_metadata, @namespace_meta) do
        assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time - (1 * 86_400), {}))
        assert(@strategy.id_cache.key?(@cache_key))
      end
    end
  end

  it 'when metadata is not cached and no metadata can be fetched and not allowing orphans' do
    # we should never see this since pod meta should not be retrievable
    # unless the namespace exists
    @strategy.stub(:fetch_pod_metadata, @pod_meta) do
      @strategy.stub(:fetch_namespace_metadata, {}) do
        assert_empty(@strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time - (1 * 86_400), {}))
      end
    end
  end

  it 'when metadata is not cached and no metadata can be fetched and allowing orphans' do
    # we should never see this since pod meta should not be retrievable
    # unless the namespace exists
    @strategy.allow_orphans = true
    exp = { 'orphaned_namespace' => 'namespace', 'namespace_name' => '.orphaned', 'namespace_id' => 'orphaned' }
    @strategy.stub(:fetch_pod_metadata, @pod_meta) do
      @strategy.stub(:fetch_namespace_metadata, {}) do
        assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time - (1 * 86_400), {}))
      end
    end
  end

  it 'when metadata is not cached and no metadata can be fetched and not allowing orphans for multiple records' do
    # processing a batch of records with no meta. ideally we only hit the api server once
    batch_miss_cache = {}
    @strategy.stub(:fetch_pod_metadata, {}) do
      @strategy.stub(:fetch_namespace_metadata, {}) do
        assert_empty(@strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, batch_miss_cache))
      end
    end

    assert_empty(@strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, batch_miss_cache))
  end

  it 'when metadata is not cached and no metadata can be fetched and allowing orphans for multiple records' do
    # we should never see this since pod meta should not be retrievable
    # unless the namespace exists
    @strategy.allow_orphans = true
    exp = { 'orphaned_namespace' => 'namespace', 'namespace_name' => '.orphaned', 'namespace_id' => 'orphaned' }
    batch_miss_cache = {}
    @strategy.stub(:fetch_pod_metadata, {}) do
      @strategy.stub(:fetch_namespace_metadata, {}) do
        assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, batch_miss_cache))
      end
    end

    assert_equal(exp, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, batch_miss_cache))
  end

  it 'when the lookup for a pod UID returns another pod with the same name' do
    # the API server cache can still have the old pod
    @strategy.failed_pod_lookups = KubernetesMetadata::FailedLookups.new(100, 10)
    calls = 0
    fetch_pod = lambda do |_namespace_name, _pod_name|
      calls += 1
      @strategy.cache['old_pod_uuid'] = { 'pod_id' => 'old_pod_uuid', 'labels' => { 'meta' => 'old' } }
    end
    @strategy.namespace_cache[@namespace_uuid] = @namespace_meta
    @strategy.stub(:fetch_pod_metadata, fetch_pod) do
      @strategy.stub(:fetch_namespace_metadata, @namespace_meta) do
        3.times do
          assert_equal({ 'pod_id' => 'new_pod_uuid', 'namespace_id' => @namespace_uuid },
                       @strategy.get_pod_metadata('new_pod_uuid', 'namespace', 'pod', @time, {}, key_is_pod_id: true))
        end
      end
    end

    assert_equal(1, calls)
    assert_equal(1, @strategy.stats[:pod_lookup_other_pod])
  end

  it 'when the lookup for a container ID returns a pod that lists other container IDs' do
    # the pod lists only its current containers, not one that restarted
    pod = { 'pod_id' => @pod_uuid,
            'containers' => { 'app' => { 'name' => 'app', 'containerID' => 'restarted_container_id' } } }
    @strategy.stub(:fetch_pod_metadata, ->(_namespace_name, _pod_name) { @strategy.cache[@pod_uuid] = pod }) do
      @strategy.stub(:fetch_namespace_metadata, @namespace_meta) do
        assert_equal(@pod_uuid, @strategy.get_pod_metadata(@cache_key, 'namespace', 'pod', @time, {})['pod_id'])
      end
    end

    assert_nil(@strategy.stats[:pod_lookup_other_pod])
  end
end

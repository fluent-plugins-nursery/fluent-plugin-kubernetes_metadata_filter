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

class TestFilterKubernetesMetadata < Minitest::Spec
  include Fluent

  VAR_LOG_CONTAINER_TAG = 'var.log.containers.fabric8-console-controller-98rqc_default_fabric8-console-container-49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459.log' # rubocop:disable Layout/LineLength
  INIT_CONTAINER_ID = '0b2a1f4c2c9e41d4a5f8c7f3e6d9b8a7c6b5a4f3e2d1c0b9a8f7e6d5c4b3a2f1'
  PRIOR_CONTAINER_ID = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'
  VAR_LOG_POD_TAG = 'var.log.pods.default_fabric8-console-controller-98rqc_c76927af-f563-11e4-b32d-54ee7527188d.fabric8-console-container.0.log' # rubocop:disable Layout/LineLength

  def create_driver(conf = '')
    Test::Driver::Filter.new(Plugin::KubernetesMetadataFilter).configure(conf)
  end

  before do
    Fluent::Test.setup
    @time = Fluent::Engine.now
  end

  describe 'configure' do
    it 'check default' do
      d = create_driver

      assert_equal(1000, d.instance.cache_size)
    end

    describe 'stats_interval' do
      it 'enables stats when greater than zero' do
        d = create_driver('stats_interval 1')

        assert_equal(1, d.instance.stats_interval)
        d.instance.dump_stats

        refute_nil(d.instance.instance_variable_get(:@curr_time))
      end

      it 'disables stats when <= zero' do
        d = create_driver('stats_interval 0')

        assert_equal(0, d.instance.stats_interval)
        d.instance.dump_stats

        assert_nil(d.instance.instance_variable_get(:@curr_time))
      end
    end

    describe 'ignore_nil' do
      it 'keeps nil values out of the caches when true' do
        d = create_driver('ignore_nil true')

        assert(d.instance.ignore_nil)
        [:@id_cache, :@cache, :@namespace_cache].each do |name|
          cache = d.instance.instance_variable_get(name)
          cache.getset('uid') { nil }

          refute(cache.key?('uid'), "#{name} stored nil")
        end
      end

      it 'caches nil values when false' do
        d = create_driver('ignore_nil false')

        refute(d.instance.ignore_nil)
        [:@id_cache, :@cache, :@namespace_cache].each do |name|
          cache = d.instance.instance_variable_get(name)
          cache.getset('uid') { nil }

          assert(cache.key?('uid'), "#{name} did not store nil")
        end
      end
    end

    it 'rejects a negative pod_lookup_retry_interval' do
      assert_raises(Fluent::ConfigError) do
        create_driver('pod_lookup_retry_interval -1')
      end
    end

    it 'rejects a negative namespace_lookup_retry_interval' do
      assert_raises(Fluent::ConfigError) do
        create_driver('namespace_lookup_retry_interval -1')
      end
    end

    it 'check test_api_adapter' do
      d = create_driver('test_api_adapter KubernetesMetadata::TestApiAdapter')

      assert_equal('KubernetesMetadata::TestApiAdapter', d.instance.test_api_adapter)
    end

    it 'extends the client with the test api adapter when kubernetes_url is set' do
      d = create_driver('
        kubernetes_url https://localhost:8443
        watch false
        test_api_adapter KubernetesMetadata::TestApiAdapter
      ')
      client = d.instance.instance_variable_get(:@client)

      assert_equal('KubernetesMetadata::TestApiAdapter', d.instance.test_api_adapter)
      assert_includes(client.singleton_class.ancestors, KubernetesMetadata::TestApiAdapter)
    end

    it 'kubernetes url' do
      VCR.use_cassette('valid_kubernetes_api_server') do
        d = create_driver('
          kubernetes_url https://localhost:8443
          watch false
        ')

        assert_equal('https://localhost:8443', d.instance.kubernetes_url)
        assert_equal(1000, d.instance.cache_size)
      end
    end

    it 'cache size' do
      VCR.use_cassette('valid_kubernetes_api_server') do
        d = create_driver('
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
        ')

        assert_equal('https://localhost:8443', d.instance.kubernetes_url)
        assert_equal(1, d.instance.cache_size)
      end
    end

    it 'invalid API server config' do
      VCR.use_cassette('invalid_api_server_config') do
        assert_raises(Fluent::ConfigError) do
          create_driver('
            kubernetes_url https://localhost:8443
            bearer_token_file test/plugin/test.token
            watch false
            verify_ssl false
          ')
        end
      end
    end

    it 'service account credentials' do
      VCR.use_cassette('valid_kubernetes_api_server') do
        ENV['KUBERNETES_SERVICE_HOST'] = 'localhost'
        ENV['KUBERNETES_SERVICE_PORT'] = '8443'

        Dir.mktmpdir do |dir|
          # Fake token file and CA crt.
          expected_cert_path = File.join(dir, Plugin::KubernetesMetadataFilter::K8_POD_CA_CERT)
          expected_token_path = File.join(dir, Plugin::KubernetesMetadataFilter::K8_POD_TOKEN)

          FileUtils.touch(expected_cert_path)
          FileUtils.touch(expected_token_path)

          d = create_driver("
            watch false
            secret_dir #{dir}
          ")

          assert_equal('https://localhost:8443/api', d.instance.kubernetes_url)
          assert_equal(d.instance.ca_file, expected_cert_path)
          assert_equal(d.instance.bearer_token_file, expected_token_path)
        end
      ensure
        ENV['KUBERNETES_SERVICE_HOST'] = nil
        ENV['KUBERNETES_SERVICE_PORT'] = nil
      end
    end

    it 'client key of any algorithm' do
      Dir.mktmpdir do |dir|
        { 'rsa' => OpenSSL::PKey::RSA.generate(2048),
          'ec' => OpenSSL::PKey::EC.generate('prime256v1'),
          'ed25519' => OpenSSL::PKey.generate_key('ED25519') }.each do |name, key|
          cert = OpenSSL::X509::Certificate.new
          cert.version = 2
          cert.serial = 1
          cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=#{name}")
          cert.public_key = key
          cert.not_before = Time.now
          cert.not_after = Time.now + 3600
          cert.sign(key, name == 'ed25519' ? nil : OpenSSL::Digest.new('SHA256'))
          cert_path = File.join(dir, "#{name}.crt")
          key_path = File.join(dir, "#{name}.key")
          File.write(cert_path, cert.to_pem)
          File.write(key_path, key.private_to_pem)

          VCR.use_cassette('valid_kubernetes_api_server') do
            d = create_driver("
              kubernetes_url https://localhost:8443
              watch false
              client_cert #{cert_path}
              client_key #{key_path}
            ")

            assert_equal(key.public_to_der,
                         d.instance.instance_variable_get(:@ssl_options)[:client_key].public_to_der)
          end
        end
      end
    end

    it 'service account credential files are tested for existence' do
      VCR.use_cassette('valid_kubernetes_api_server') do
        ENV['KUBERNETES_SERVICE_HOST'] = 'localhost'
        ENV['KUBERNETES_SERVICE_PORT'] = '8443'

        Dir.mktmpdir do |dir|
          d = create_driver("
            watch false
            secret_dir #{dir}
          ")

          assert_equal('https://localhost:8443/api', d.instance.kubernetes_url)
          assert_nil(d.instance.ca_file)
          assert_nil(d.instance.bearer_token_file)
        end
      ensure
        ENV['KUBERNETES_SERVICE_HOST'] = nil
        ENV['KUBERNETES_SERVICE_PORT'] = nil
      end
    end
  end

  describe 'filter' do
    def emit(
      msg = {},
      config = '
        kubernetes_url https://localhost:8443
        watch false
        cache_size 1
      ',
      d: nil # rubocop:disable Naming/MethodParameterName
    )
      d = create_driver(config) if d.nil?
      d.run(default_tag: VAR_LOG_CONTAINER_TAG) do
        d.feed(@time, msg)
      end
      d.filtered.map(&:last)
    end

    def emit_with_tag(tag, msg = {}, config = '
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
        ')
      d = create_driver(config)
      d.run(default_tag: tag) do
        d.feed(@time, msg)
      end
      d.filtered.map(&:last)
    end

    describe 'parsing_pod_metadata when container_status is missing from the pod status' do
      it 'using the tag_to_kubernetes_name_regexp for /var/log/containers ' do
        VCR.use_cassettes([
                            { name: 'valid_kubernetes_api_server' },
                            { name: 'kubernetes_get_api_v1' },
                            { name: 'kubernetes_get_namespace_default' },
                            { name: 'kubernetes_get_pod_container_init' }
                          ]) do
          filtered = emit({}, "
            kubernetes_url https://localhost:8443
            watch false
            cache_size 1
          ")
          expected_kube_metadata = {
            'docker' => {
              'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
            },
            'kubernetes' => {
              'container_image' => 'fabric8/hawtio-kubernetes:latest',
              'container_name' => 'fabric8-console-container',
              'host' => 'jimmi-redhat.localnet',
              'pod_name' => 'fabric8-console-controller-98rqc',
              'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
              'namespace_name' => 'default',
              'namespace_labels' => {
                'tenant' => 'test'
              },
              'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
              'pod_ip' => '172.17.0.8',
              'master_url' => 'https://localhost:8443',
              'labels' => {
                'component' => 'fabric8Console'
              }
            }
          }

          assert_equal(expected_kube_metadata, filtered[0])
        end
      end

      it 'using the tag_to_kubernetes_name_regexp for /var/log/pods' do
        VCR.use_cassettes([
                            { name: 'valid_kubernetes_api_server' },
                            { name: 'kubernetes_get_api_v1' },
                            { name: 'kubernetes_get_namespace_default' },
                            { name: 'kubernetes_get_pod_container_init' }
                          ]) do
          filtered = emit_with_tag(VAR_LOG_POD_TAG, {}, "
            kubernetes_url https://localhost:8443
            watch false
            cache_size 1
          ")
          expected_kube_metadata = {
            'kubernetes' => {
              'container_image' => 'fabric8/hawtio-kubernetes:latest',
              'container_name' => 'fabric8-console-container',
              'host' => 'jimmi-redhat.localnet',
              'pod_name' => 'fabric8-console-controller-98rqc',
              'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
              'namespace_name' => 'default',
              'namespace_labels' => {
                'tenant' => 'test'
              },
              'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
              'pod_ip' => '172.17.0.8',
              'master_url' => 'https://localhost:8443',
              'labels' => {
                'component' => 'fabric8Console'
              }
            }
          }

          assert_equal(expected_kube_metadata, filtered[0])
        end
      end
    end

    it 'tells the cache strategy whether the cache key is the pod UID' do
      VCR.use_cassettes([{ name: 'valid_kubernetes_api_server' }, { name: 'kubernetes_get_api_v1' }]) do
        driver = create_driver('
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
        ')
        keys = []
        get_pod_metadata = lambda do |key, *_args, key_is_pod_id: false|
          keys << [key, key_is_pod_id]
          {}
        end
        driver.instance.stub(:get_pod_metadata, get_pod_metadata) do
          [VAR_LOG_CONTAINER_TAG, VAR_LOG_POD_TAG].each do |tag|
            driver.run(default_tag: tag) { driver.feed(@time, {}) }
          end
        end

        assert_equal([['49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459', false],
                      ['c76927af-f563-11e4-b32d-54ee7527188d', true]], keys)
      end
    end

    it "inability to connect to the api server handles exception and doesn't block pipeline" do
      VCR.use_cassettes([{ name: 'valid_kubernetes_api_server' }, { name: 'kubernetes_get_api_v1' }]) do
        driver = create_driver('
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
        ')
        stub_request(
          :any,
          'https://localhost:8443/api/v1/namespaces/default/pods/fabric8-console-controller-98rqc'
        ).to_raise(SocketError.new('error from pod fetch'))
        stub_request(
          :any,
          'https://localhost:8443/api/v1/namespaces/default'
        ).to_raise(SocketError.new('socket error from namespace fetch'))
        filtered = emit({ 'time' => '2015-05-08T09:22:01Z' }, '', d: driver)
        expected_kube_metadata = {
          'time' => '2015-05-08T09:22:01Z',
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'namespace_id' => 'orphaned',
            'namespace_name' => '.orphaned',
            'orphaned_namespace' => 'default'
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end

    describe 'when the tag has the pod UID' do
      let(:pod_uid) { 'c76927af-f563-11e4-b32d-54ee7527188d' }

      let(:pod_url) { %r{\Ahttps://localhost:8443/api/v1/namespaces/default/pods/fabric8-console-controller-98rqc} }

      def pod_body(uid, annotations = {})
        {
          kind: 'Pod', apiVersion: 'v1',
          metadata: { name: 'fabric8-console-controller-98rqc', namespace: 'default', uid: uid,
                      labels: { app: 'console' }, annotations: annotations },
          spec: {}, status: {}
        }.to_json
      end

      # Each lookup of the pod gets the next of the bodies, and the last one after them.
      def run_with_pods(bodies, records: 1, config: '')
        VCR.use_cassettes([{ name: 'valid_kubernetes_api_server' }, { name: 'kubernetes_get_api_v1' }]) do
          driver = create_driver("kubernetes_url https://localhost:8443\nwatch false\n#{config}")
          namespace = {
            kind: 'Namespace', apiVersion: 'v1',
            metadata: { name: 'default', uid: 'ns-uid', creationTimestamp: '2015-01-01T00:00:00Z' }
          }
          stub_request(:get, pod_url).to_return(*bodies.map { |body| { body: body } })
          stub_request(:get, %r{\Ahttps://localhost:8443/api/v1/namespaces/default(\?|\z)})
            .to_return(body: namespace.to_json)
          driver.run(default_tag: VAR_LOG_POD_TAG) { records.times { driver.feed(@time, {}) } }
          [driver.filtered_records.map { |record| record['kubernetes'] }, driver.instance]
        end
      end

      def run_with_pod(uid, annotations = {})
        records, filter = run_with_pods([pod_body(uid, annotations)])
        [records.first, filter]
      end

      it 'keeps the pod with this UID' do
        kubernetes, = run_with_pod(pod_uid)

        assert_equal([pod_uid, { 'app' => 'console' }], kubernetes.values_at('pod_id', 'labels'))
      end

      it 'does not use or cache another pod with the same name' do
        kubernetes, filter = run_with_pod('other-pod-uid')

        assert_nil(kubernetes['labels'])
        assert_equal(1, filter.instance_variable_get(:@stats)[:pod_lookup_other_pod])
        assert_nil(filter.instance_variable_get(:@cache)['other-pod-uid'])
      end

      it 'keeps the mirror pod of the static pod with this UID' do
        kubernetes, = run_with_pod('mirror-pod-uid', 'kubernetes.io/config.mirror': pod_uid)

        assert_equal(['mirror-pod-uid', { 'app' => 'console' }, nil],
                     kubernetes.values_at('pod_id', 'labels', 'annotations'))
      end

      it 'does not use the mirror pod of another static pod' do
        kubernetes, filter = run_with_pod('mirror-pod-uid', 'kubernetes.io/config.mirror': 'other-static-pod-uid')

        assert_nil(kubernetes['labels'])
        assert_equal(1, filter.instance_variable_get(:@stats)[:pod_lookup_other_pod])
      end

      it 'uses the cached mirror pod once a retry finds it' do
        records, = run_with_pods(
          [pod_body('other-mirror-pod-uid', 'kubernetes.io/config.mirror': 'other-static-pod-uid'),
           pod_body('mirror-pod-uid', 'kubernetes.io/config.mirror': pod_uid)],
          records: 4, config: 'pod_lookup_retry_interval 0'
        )

        found = records.map { |kubernetes| kubernetes['labels'] && [kubernetes['pod_id'], kubernetes['labels']['app']] }

        assert_equal([nil] + ([['mirror-pod-uid', 'console']] * 3), found)
        assert_requested(:get, pod_url, times: 2)
      end
    end

    describe 'when the pod is not found' do
      let(:pod_url) { %r{\Ahttps://localhost:8443/api/v1/namespaces/default/pods/fabric8-console-controller-98rqc} }
      let(:namespace_url) { %r{\Ahttps://localhost:8443/api/v1/namespaces/default(\?|\z)} }
      let(:not_found) do
        body = { kind: 'Status', apiVersion: 'v1', status: 'Failure', reason: 'NotFound', code: 404 }
        { status: 404, body: body.to_json }
      end

      def run_with_missing_pod(config, namespace_found: true)
        VCR.use_cassettes([{ name: 'valid_kubernetes_api_server' }, { name: 'kubernetes_get_api_v1' }]) do
          driver = create_driver("kubernetes_url https://localhost:8443\nwatch false\n#{config}")
          stub_request(:get, pod_url).to_return(not_found)
          namespace = {
            body: {
              kind: 'Namespace', apiVersion: 'v1',
              metadata: { name: 'default', uid: 'ns-uid', creationTimestamp: '2015-01-01T00:00:00Z' }
            }.to_json
          }
          stub_request(:get, namespace_url).to_return(namespace_found ? namespace : not_found)
          driver.run(default_tag: VAR_LOG_CONTAINER_TAG) { yield driver }
        end
      end

      it 'looks it up once within pod_lookup_retry_interval' do
        run_with_missing_pod('') { |d| Fluent::Clock.freeze { 3.times { d.feed(@time, {}) } } }

        assert_requested(:get, pod_url, times: 1)
      end

      it 'looks it up for every record when pod_lookup_retry_interval is 0' do
        run_with_missing_pod('pod_lookup_retry_interval 0') { |d| 3.times { d.feed(@time, {}) } }

        assert_requested(:get, pod_url, times: 3)
      end

      it 'waits for the interval on the monotonic clock when the wall clock steps back' do
        now = Time.now
        clock = Fluent::Clock.now
        run_with_missing_pod('pod_lookup_retry_interval 1') do |d|
          Fluent::Clock.freeze(clock) { Time.stub(:now, now) { d.feed(@time, {}) } }
          Fluent::Clock.freeze(clock + 0.5) { Time.stub(:now, now - 300) { d.feed(@time, {}) } }

          assert_requested(:get, pod_url, times: 1)
          Fluent::Clock.freeze(clock + 2) { Time.stub(:now, now - 300) { d.feed(@time, {}) } }
        end

        assert_requested(:get, pod_url, times: 2)
      end

      it 'looks up a deleted namespace once within namespace_lookup_retry_interval' do
        run_with_missing_pod('', namespace_found: false) do |d|
          Fluent::Clock.freeze { 3.times { d.feed(@time, {}) } }
        end

        assert_requested(:get, namespace_url, times: 1)
      end

      it 'looks up a deleted namespace for every record when namespace_lookup_retry_interval is 0' do
        run_with_missing_pod('namespace_lookup_retry_interval 0', namespace_found: false) do |d|
          3.times { d.feed(@time, {}) }
        end

        assert_requested(:get, namespace_url, times: 3)
      end

      it 'skips the pod lookup while a namespace failure is remembered' do
        run_with_missing_pod('pod_lookup_retry_interval 0', namespace_found: false) do |d|
          Fluent::Clock.freeze { 3.times { d.feed(@time, {}) } }
        end

        assert_requested(:get, pod_url, times: 1)
      end
    end

    it 'with docker & kubernetes metadata where id cache hit and metadata miss' do
      VCR.use_cassettes([{ name: 'valid_kubernetes_api_server' }, { name: 'kubernetes_get_api_v1' }]) do
        driver = create_driver('
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
        ')
        cache = driver.instance.instance_variable_get(:@id_cache)
        cache['49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'] = {
          pod_id: 'c76927af-f563-11e4-b32d-54ee7527188d',
          namespace_id: '898268c8-4a36-11e5-9d81-42010af0194c'
        }
        stub_request(:any, 'https://localhost:8443/api/v1/namespaces/default/pods/fabric8-console-controller-98rqc').to_timeout
        stub_request(:any, 'https://localhost:8443/api/v1/namespaces/default').to_timeout
        filtered = emit({ 'time' => '2015-05-08T09:22:01Z' }, '', d: driver)
        expected_kube_metadata = {
          'time' => '2015-05-08T09:22:01Z',
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'namespace_name' => 'default',
            'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d'
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end

    it 'with docker & kubernetes metadata where id cache hit and metadata is reloaded' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        driver = create_driver('
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
        ')
        cache = driver.instance.instance_variable_get(:@id_cache)
        cache['49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'] = {
          pod_id: 'c76927af-f563-11e4-b32d-54ee7527188d',
          namespace_id: '898268c8-4a36-11e5-9d81-42010af0194c'
        }
        filtered = emit({ 'time' => '2015-05-08T09:22:01Z' }, '', d: driver)
        expected_kube_metadata = {
          'time' => '2015-05-08T09:22:01Z',
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'host' => 'jimmi-redhat.localnet',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'container_image' => 'fabric8/hawtio-kubernetes:latest',
            'container_image_id' => 'docker://b2bd1a24a68356b2f30128e6e28e672c1ef92df0d9ec01ec0c7faea5d77d2303',
            'namespace_name' => 'default',
            'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
            'namespace_labels' => {
              'tenant' => 'test'
            },
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
            'pod_ip' => '172.17.0.8',
            'master_url' => 'https://localhost:8443',
            'labels' => {
              'component' => 'fabric8Console'
            }
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end

    it 'with docker & kubernetes metadata' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit({ 'time' => '2015-05-08T09:22:01Z' })
        expected_kube_metadata = {
          'time' => '2015-05-08T09:22:01Z',
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'host' => 'jimmi-redhat.localnet',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'container_image' => 'fabric8/hawtio-kubernetes:latest',
            'container_image_id' => 'docker://b2bd1a24a68356b2f30128e6e28e672c1ef92df0d9ec01ec0c7faea5d77d2303',
            'namespace_name' => 'default',
            'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
            'namespace_labels' => {
              'tenant' => 'test'
            },
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
            'pod_ip' => '172.17.0.8',
            'master_url' => 'https://localhost:8443',
            'labels' => {
              'component' => 'fabric8Console'
            }
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end

    it 'with docker & kubernetes metadata for an init container' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod_with_init_container' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit_with_tag('var.log.containers.fabric8-console-controller-98rqc_default_init-config-0b2a1f4c2c9e41d4a5f8c7f3e6d9b8a7c6b5a4f3e2d1c0b9a8f7e6d5c4b3a2f1.log') # rubocop:disable Layout/LineLength
        expected_kube_metadata = {
          'docker' => {
            'container_id' => '0b2a1f4c2c9e41d4a5f8c7f3e6d9b8a7c6b5a4f3e2d1c0b9a8f7e6d5c4b3a2f1'
          },
          'kubernetes' => {
            'host' => 'jimmi-redhat.localnet',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'init-config',
            'container_image' => 'busybox:1.36',
            'container_image_id' => 'docker://5f0a3b6d1e4c7f2a9b8c3d6e1f4a7b2c5d8e3f6a9b4c7d2e5f8a3b6c9d4e7f2a',
            'namespace_name' => 'default',
            'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
            'namespace_labels' => {
              'tenant' => 'test'
            },
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
            'pod_ip' => '172.17.0.8',
            'master_url' => 'https://localhost:8443',
            'labels' => {
              'component' => 'fabric8Console'
            }
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end

    it 'includes the image and image ID of an ephemeral container' do
      VCR.use_cassettes([{ name: 'valid_kubernetes_api_server' }, { name: 'kubernetes_get_api_v1' }]) do
        driver = create_driver('
          kubernetes_url https://localhost:8443
          watch false
        ')
        pod = {
          metadata: { name: 'fabric8-console-controller-98rqc', namespace: 'default' },
          spec: {},
          status: {
            initContainerStatuses: [{ name: 'init-config', image: 'busybox:1.36', imageID: 'docker://init' }],
            containerStatuses: [{ name: 'app', image: 'example/app:1.0', imageID: 'docker://app' }],
            ephemeralContainerStatuses: [{ name: 'debugger', image: 'alpine:3.22', imageID: 'docker://debug' }]
          }
        }
        metadata = driver.instance.parse_pod_metadata(pod)
        tag = VAR_LOG_CONTAINER_TAG.sub('fabric8-console-container-', 'debugger-')
        driver.instance.stub(:get_pod_metadata, metadata) do
          driver.run(default_tag: tag) { driver.feed(@time, {}) }
        end

        record = driver.filtered.first.last['kubernetes']

        assert_equal('alpine:3.22', record['container_image'])
        assert_equal('docker://debug', record['container_image_id'])
        assert_equal('example/app:1.0', metadata['containers']['app']['image'])
        assert_equal('busybox:1.36', metadata['containers']['init-config']['image'])
      end
    end

    it 'keeps the container ID from the tag for a restarted init container' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod_with_restarted_init_container' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit_with_tag('var.log.containers.fabric8-console-controller-98rqc_default_init-config-0b2a1f4c2c9e41d4a5f8c7f3e6d9b8a7c6b5a4f3e2d1c0b9a8f7e6d5c4b3a2f1.log') # rubocop:disable Layout/LineLength

        assert_equal(INIT_CONTAINER_ID, filtered[0]['docker']['container_id'])
        assert_equal('busybox:1.36', filtered[0]['kubernetes']['container_image'])
      end
    end

    it 'keeps the container ID from the record for a restarted init container' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod_with_restarted_init_container' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit_with_tag('var.log.pods.default_fabric8-console-controller-98rqc_c76927af-f563-11e4-b32d-54ee7527188d.init-config.0.log', # rubocop:disable Layout/LineLength
                                 { 'docker' => { 'container_id' => INIT_CONTAINER_ID } })

        assert_equal(INIT_CONTAINER_ID, filtered[0]['docker']['container_id'])
        assert_equal('busybox:1.36', filtered[0]['kubernetes']['container_image'])
      end
    end

    it 'uses the container ID from the pod status for an init container with a /var/log/pods tag' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod_with_init_container' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit_with_tag('var.log.pods.default_fabric8-console-controller-98rqc_c76927af-f563-11e4-b32d-54ee7527188d.init-config.0.log') # rubocop:disable Layout/LineLength

        assert_equal(INIT_CONTAINER_ID, filtered[0]['docker']['container_id'])
        assert_equal('busybox:1.36', filtered[0]['kubernetes']['container_image'])
      end
    end

    it 'keeps the container ID from the tag for a restarted container' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        tag = "var.log.containers.fabric8-console-controller-98rqc_default_fabric8-console-container-#{PRIOR_CONTAINER_ID}.log" # rubocop:disable Layout/LineLength
        filtered = emit_with_tag(tag)

        assert_equal(PRIOR_CONTAINER_ID, filtered[0]['docker']['container_id'])
        assert_equal('fabric8/hawtio-kubernetes:latest', filtered[0]['kubernetes']['container_image'])
      end
    end

    it 'keeps the container ID from the record when lookup_from_k8s_field is enabled' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        record = {
          'docker' => { 'container_id' => PRIOR_CONTAINER_ID },
          'kubernetes' => {
            'namespace_name' => 'default',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container'
          }
        }
        filtered = emit_with_tag('non-kubernetes', record)

        assert_equal(PRIOR_CONTAINER_ID, filtered[0]['docker']['container_id'])
        assert_equal('fabric8/hawtio-kubernetes:latest', filtered[0]['kubernetes']['container_image'])
      end
    end

    it 'keeps the container ID from the record for a restarted container with a /var/log/pods tag' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit_with_tag(VAR_LOG_POD_TAG, { 'docker' => { 'container_id' => PRIOR_CONTAINER_ID } })

        assert_equal(PRIOR_CONTAINER_ID, filtered[0]['docker']['container_id'])
        assert_equal('fabric8/hawtio-kubernetes:latest', filtered[0]['kubernetes']['container_image'])
      end
    end

    it 'keeps the container ID from the record with a /var/log/pods tag when lookup_from_k8s_field is disabled' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        record = {
          'docker' => { 'container_id' => PRIOR_CONTAINER_ID },
          'kubernetes' => {
            'namespace_name' => 'default',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container'
          }
        }
        config = '
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
          lookup_from_k8s_field false
        '
        filtered = emit_with_tag(VAR_LOG_POD_TAG, record, config)

        assert_equal(PRIOR_CONTAINER_ID, filtered[0]['docker']['container_id'])
        assert_equal('fabric8/hawtio-kubernetes:latest', filtered[0]['kubernetes']['container_image'])
      end
    end

    it 'uses the container ID from the pod status for a container with a /var/log/pods tag and no record ID' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit_with_tag(VAR_LOG_POD_TAG)

        assert_equal(
          '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459',
          filtered[0]['docker']['container_id']
        )
        assert_equal('fabric8/hawtio-kubernetes:latest', filtered[0]['kubernetes']['container_image'])
      end
    end

    it 'keeps a record whose container ID is a number' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        record = {
          'docker' => { 'container_id' => 123 },
          'kubernetes' => {
            'namespace_name' => 'default',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container'
          }
        }
        filtered = emit_with_tag('non-kubernetes', record)

        assert_equal(1, filtered.size)
        assert_equal('fabric8/hawtio-kubernetes:latest', filtered[0]['kubernetes']['container_image'])
      end
    end

    it 'kubernetes metadata is cloned so it further processing does not modify the cache' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        d = create_driver('
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1')
        d.run(default_tag: VAR_LOG_POD_TAG) do
          d.feed(@time, { 'time' => '2015-05-08T09:22:01Z' })
          d.feed(@time, { 'time' => '2015-05-08T09:22:01Z' })
        end
        filtered = d.filtered.map(&:last)

        refute_same(
          filtered[0]['kubernetes']['labels'].object_id, filtered[1]['kubernetes']['labels'].object_id,
          'Exp. meta to be cloned'
        )
      end
    end

    it 'with docker & kubernetes metadata & namespace_id enabled' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default', options: { allow_playback_repeats: true } }
                        ]) do
        filtered = emit({}, '
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
        ')
        expected_kube_metadata = {
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'host' => 'jimmi-redhat.localnet',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'container_image' => 'fabric8/hawtio-kubernetes:latest',
            'container_image_id' => 'docker://b2bd1a24a68356b2f30128e6e28e672c1ef92df0d9ec01ec0c7faea5d77d2303',
            'namespace_name' => 'default',
            'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
            'namespace_labels' => {
              'tenant' => 'test'
            },
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
            'pod_ip' => '172.17.0.8',
            'master_url' => 'https://localhost:8443',
            'labels' => {
              'component' => 'fabric8Console'
            }
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end

    it 'with docker & kubernetes metadata using bearer token' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server_using_token' },
                          { name: 'kubernetes_get_api_v1_using_token' },
                          { name: 'kubernetes_get_pod_using_token' },
                          { name: 'kubernetes_get_namespace_default_using_token' }
                        ]) do
        filtered = emit({}, '
          kubernetes_url https://localhost:8443
          verify_ssl false
          watch false
          bearer_token_file test/plugin/test.token
        ')
        expected_kube_metadata = {
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'host' => 'jimmi-redhat.localnet',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'container_image' => 'fabric8/hawtio-kubernetes:latest',
            'container_image_id' => 'docker://b2bd1a24a68356b2f30128e6e28e672c1ef92df0d9ec01ec0c7faea5d77d2303',
            'namespace_name' => 'default',
            'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
            'pod_ip' => '172.17.0.8',
            'master_url' => 'https://localhost:8443',
            'labels' => {
              'component' => 'fabric8Console'
            }
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end

    it 'with docker & kubernetes metadata but no configured api server' do
      filtered = emit({}, '')
      expected_kube_metadata = {
        'docker' => {
          'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
        },
        'kubernetes' => {
          'pod_name' => 'fabric8-console-controller-98rqc',
          'container_name' => 'fabric8-console-container',
          'namespace_name' => 'default'
        }
      }

      assert_equal(expected_kube_metadata, filtered[0])
    end

    it 'with docker & inaccessible kubernetes metadata' do
      stub_request(:any, 'https://localhost:8443/api').to_return(
        'body' => {
          'versions' => ['v1beta3', 'v1']
        }.to_json
      )
      stub_request(:any, 'https://localhost:8443/api/v1/namespaces/default/pods/fabric8-console-controller-98rqc').to_timeout
      stub_request(:any, 'https://localhost:8443/api/v1/namespaces/default').to_timeout
      filtered = emit
      expected_kube_metadata = {
        'docker' => {
          'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
        },
        'kubernetes' => {
          'pod_name' => 'fabric8-console-controller-98rqc',
          'container_name' => 'fabric8-console-container',
          'namespace_name' => '.orphaned',
          'orphaned_namespace' => 'default',
          'namespace_id' => 'orphaned'
        }
      }

      assert_equal(expected_kube_metadata, filtered[0])
    end

    it 'with dot in pod name' do
      stub_request(:any, 'https://localhost:8443/api').to_return(
        'body' => {
          'versions' => ['v1beta3', 'v1']
        }.to_json
      )
      stub_request(:any, 'https://localhost:8443/api/v1/namespaces/default/pods/fabric8-console-controller.98rqc').to_timeout
      filtered = emit_with_tag(
        'var.log.containers.fabric8-console-controller.98rqc_default_fabric8-console-container-49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459.log', # rubocop:disable Layout/LineLength
        {},
        ''
      )
      expected_kube_metadata = {
        'docker' => {
          'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
        },
        'kubernetes' => {
          'pod_name' => 'fabric8-console-controller.98rqc',
          'container_name' => 'fabric8-console-container',
          'namespace_name' => 'default'
        }
      }

      assert_equal(expected_kube_metadata, filtered[0])
    end

    it 'with docker metadata, non-kubernetes' do
      filtered = emit_with_tag('non-kubernetes', {}, '')

      refute(filtered[0].key?(:kubernetes))
    end

    it 'ignores invalid json in log field' do
      json_log = "{'foo':123}"
      msg = {
        'log' => json_log
      }
      filtered = emit_with_tag('non-kubernetes', msg, '')

      assert_equal(msg, filtered[0])
    end

    it 'with kubernetes annotations' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_docker_metadata_annotations' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit({}, '
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
          annotation_match [ "^custom.+", "two"]
        ')
        expected_kube_metadata = {
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'host' => 'jimmi-redhat.localnet',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'container_image' => 'fabric8/hawtio-kubernetes:latest',
            'container_image_id' => 'docker://b2bd1a24a68356b2f30128e6e28e672c1ef92df0d9ec01ec0c7faea5d77d2303',
            'namespace_name' => 'default',
            'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
            'pod_ip' => '172.17.0.8',
            'master_url' => 'https://localhost:8443',
            'labels' => {
              'component' => 'fabric8Console'
            },
            'annotations' => {
              'custom.field1' => 'hello_kitty',
              'field.two' => 'value'
            }
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end

    it 'with kubernetes namespace annotations' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_docker_metadata_annotations' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit({}, '
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
          annotation_match [ "^custom.+", "two", "workspace*"]
        ')
        expected_kube_metadata = {
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'host' => 'jimmi-redhat.localnet',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'namespace_name' => 'default',
            'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
            'container_image' => 'fabric8/hawtio-kubernetes:latest',
            'container_image_id' => 'docker://b2bd1a24a68356b2f30128e6e28e672c1ef92df0d9ec01ec0c7faea5d77d2303',
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
            'pod_ip' => '172.17.0.8',
            'master_url' => 'https://localhost:8443',
            'labels' => {
              'component' => 'fabric8Console'
            },
            'annotations' => {
              'custom.field1' => 'hello_kitty',
              'field.two' => 'value'
            },
            'namespace_annotations' => {
              'workspaceId' => 'myWorkspaceName'
            }
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end

    it 'with kubernetes namespace annotations no match' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_docker_metadata_annotations' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit({}, '
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
          annotation_match [ "noMatch*"]
        ')
        expected_kube_metadata = {
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'host' => 'jimmi-redhat.localnet',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'container_image' => 'fabric8/hawtio-kubernetes:latest',
            'container_image_id' => 'docker://b2bd1a24a68356b2f30128e6e28e672c1ef92df0d9ec01ec0c7faea5d77d2303',
            'namespace_name' => 'default',
            'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
            'pod_ip' => '172.17.0.8',
            'master_url' => 'https://localhost:8443',
            'labels' => {
              'component' => 'fabric8Console'
            }
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end

    it 'processes all events when reading from MessagePackEventStream' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        entries = [[@time, { 'time' => '2015-05-08T09:22:01Z' }], [@time, { 'time' => '2015-05-08T09:22:01Z' }]]
        array_stream = Fluent::ArrayEventStream.new(entries)
        msgpack_stream = Fluent::MessagePackEventStream.new(array_stream.to_msgpack_stream)

        d = create_driver('
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
          stats_interval 0
        ')
        d.run do
          d.feed(VAR_LOG_CONTAINER_TAG, msgpack_stream)
        end
        filtered = d.filtered.map(&:last)

        expected_kube_metadata = {
          'time' => '2015-05-08T09:22:01Z',
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'host' => 'jimmi-redhat.localnet',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'container_image' => 'fabric8/hawtio-kubernetes:latest',
            'container_image_id' => 'docker://b2bd1a24a68356b2f30128e6e28e672c1ef92df0d9ec01ec0c7faea5d77d2303',
            'namespace_name' => 'default',
            'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
            'namespace_labels' => {
              'tenant' => 'test'
            },
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
            'pod_ip' => '172.17.0.8',
            'master_url' => 'https://localhost:8443',
            'labels' => {
              'component' => 'fabric8Console'
            }
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
        assert_equal(expected_kube_metadata, filtered[1])
      end
    end

    it 'with docker & kubernetes metadata using skip config params' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit({}, '
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
          skip_labels true
          skip_container_metadata true
          skip_master_url true
          skip_namespace_metadata true
        ')
        expected_kube_metadata = {
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'host' => 'jimmi-redhat.localnet',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'namespace_name' => 'default',
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
            'pod_ip' => '172.17.0.8'
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end

    it 'with docker & kubernetes metadata using skip namespace labels config param' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit({}, '
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
          stats_interval 0
          skip_namespace_labels true
          skip_master_url true
        ')
        expected_kube_metadata = {
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'host' => 'jimmi-redhat.localnet',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'container_image' => 'fabric8/hawtio-kubernetes:latest',
            'container_image_id' => 'docker://b2bd1a24a68356b2f30128e6e28e672c1ef92df0d9ec01ec0c7faea5d77d2303',
            'namespace_name' => 'default',
            'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
            'pod_ip' => '172.17.0.8',
            'labels' => {
              'component' => 'fabric8Console'
            }
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end

    it 'with docker & kubernetes metadata using skip pod labels config param' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit({}, '
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
          stats_interval 0
          skip_pod_labels true
          skip_master_url true
        ')
        expected_kube_metadata = {
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'host' => 'jimmi-redhat.localnet',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'container_image' => 'fabric8/hawtio-kubernetes:latest',
            'container_image_id' => 'docker://b2bd1a24a68356b2f30128e6e28e672c1ef92df0d9ec01ec0c7faea5d77d2303',
            'namespace_name' => 'default',
            'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
            'namespace_labels' => {
              'tenant' => 'test'
            },
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
            'pod_ip' => '172.17.0.8'
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end

    it 'with docker & kubernetes metadata using include ownerrefs metadata' do
      VCR.use_cassettes([
                          { name: 'valid_kubernetes_api_server' },
                          { name: 'kubernetes_get_api_v1' },
                          { name: 'kubernetes_get_pod_with_ownerrefs' },
                          { name: 'kubernetes_get_namespace_default' }
                        ]) do
        filtered = emit({}, '
          kubernetes_url https://localhost:8443
          watch false
          cache_size 1
          stats_interval 0
          skip_pod_labels true
          skip_master_url true
          include_ownerrefs_metadata true
        ')
        expected_kube_metadata = {
          'docker' => {
            'container_id' => '49095a2894da899d3b327c5fde1e056a81376cc9a8f8b09a195f2a92bceed459'
          },
          'kubernetes' => {
            'host' => 'jimmi-redhat.localnet',
            'pod_name' => 'fabric8-console-controller-98rqc',
            'container_name' => 'fabric8-console-container',
            'container_image' => 'fabric8/hawtio-kubernetes:latest',
            'container_image_id' => 'docker://b2bd1a24a68356b2f30128e6e28e672c1ef92df0d9ec01ec0c7faea5d77d2303',
            'namespace_name' => 'default',
            'namespace_id' => '898268c8-4a36-11e5-9d81-42010af0194c',
            'namespace_labels' => {
              'tenant' => 'test'
            },
            'pod_id' => 'c76927af-f563-11e4-b32d-54ee7527188d',
            'pod_ip' => '172.17.0.8',
            'ownerrefs' => [{
              'kind' => 'ReplicaSet',
              'name' => 'fabric8-console-controller'
            }]
          }
        }

        assert_equal(expected_kube_metadata, filtered[0])
      end
    end
  end
end

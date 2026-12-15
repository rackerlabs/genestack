# Prometheus

Genestack uses the `kube-prometheus-stack` chart to deploy Prometheus, Alertmanager, node-exporter, and kube-state-metrics into the `monitoring` namespace.

## Paths

* Base Helm values: `/opt/genestack-observability/helm-configs/kube-prometheus-stack/`
* Service overrides: `/etc/genestack/helm-configs/observability/kube-prometheus-stack/`
* Base Kustomize: `/opt/genestack-observability/kustomize/kube-prometheus-stack/base/`
* Kustomize overlay: `/etc/genestack/kustomize/observability/kube-prometheus-stack/overlay/`

## Install

```shell
/opt/genestack/bin/install-observability.sh kube-prometheus-stack
```

## Verify

```shell
kubectl -n monitoring get pods -l app.kubernetes.io/instance=kube-prometheus-stack
kubectl -n monitoring get prometheus,alertmanager
```

## Monitor a External Ceph cluster

Prometheus can scrape an external Ceph cluster directly for Skyline Monitor Center. The Ceph manager endpoint provides cluster capacity, health, and OSD latency. The exporter endpoints provide the OSD counters for IOPS and bandwidth.

The example uses HTTP endpoints from a cephadm deployment. Replace the hosts, ports, and connection settings with the endpoints exposed by your Ceph cluster. Make sure Prometheus can reach them, the `ScrapeConfig` CRD is installed, and the namespace and labels match the Prometheus selectors.

Save this as `external-ceph-scrapeconfig.yaml`.

```yaml
apiVersion: monitoring.coreos.com/v1alpha1
kind: ScrapeConfig
metadata:
  name: external-ceph-mgr
  namespace: monitoring
  labels:
    release: kube-prometheus-stack
spec:
  scheme: HTTP
  metricsPath: /metrics
  scrapeInterval: 15s
  staticConfigs:
    - targets:
        - ceph-mgr.example.net:9283
      labels:
        ceph_cluster: external-ceph
---
apiVersion: monitoring.coreos.com/v1alpha1
kind: ScrapeConfig
metadata:
  name: external-ceph-exporter
  namespace: monitoring
  labels:
    release: kube-prometheus-stack
spec:
  scheme: HTTP
  metricsPath: /metrics
  scrapeInterval: 15s
  staticConfigs:
    - targets:
        - ceph-osd-1.example.net:9926
        - ceph-osd-2.example.net:9926
        - ceph-osd-3.example.net:9926
      labels:
        ceph_cluster: external-ceph
```

Apply the configuration and check that the manager and each exporter are **UP** on the Prometheus **Targets** page. In Skyline, check **Monitor Center → Storage Clusters** for usage, IOPS, bandwidth, and OSD latency.

```shell
kubectl apply -f external-ceph-scrapeconfig.yaml
```

**Monitoring Overview → Disk allocation** uses Cinder pool metrics from the OpenStack exporter. If your Skyline version expects the legacy metric names and those metrics are absent, apply this compatibility rule. Match its namespace and labels to the Prometheus rule selectors.

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: skyline-cinder-capacity-compat
  namespace: monitoring
  labels:
    release: kube-prometheus-stack
spec:
  groups:
    - name: skyline-cinder-capacity-compat
      rules:
        - record: os_cinder_volume_pools_free_capacity_gb
          expr: sum(openstack_cinder_pool_capacity_free_gb)
        - record: os_cinder_volume_pools_total_capacity_gb
          expr: sum(openstack_cinder_pool_capacity_total_gb)
```

For endpoint details, see the [Ceph Prometheus module](https://docs.ceph.com/en/squid/mgr/prometheus/) and [cephadm monitoring services](https://docs.ceph.com/en/squid/cephadm/services/monitoring/). For scrape options and selectors, see the [Prometheus Operator ScrapeConfig guide](https://prometheus-operator.dev/docs/developer/scrapeconfig/).

## Alertmanager Configuration

The base Alertmanager example is stored at:

* `/opt/genestack-observability/helm-configs/kube-prometheus-stack/alertmanager_config.yaml`

If you want to customize Alertmanager, place your override file in:

* `/etc/genestack/helm-configs/observability/kube-prometheus-stack/`

Example:

```shell
read -p "webhook_url: " webhook_url
sed -i -e "s#https://webhook_url.example#${webhook_url}#" \
  /etc/genestack/helm-configs/observability/kube-prometheus-stack/alertmanager_config.yaml
```

Site-specific Helm values placed in `/etc/genestack/helm-configs/observability/kube-prometheus-stack/` continue to be included by the service installer.

Custom Genestack Prometheus alerting and recording rules are maintained separately in:

```text
/opt/genestack-observability/alerts/prometheus-alerts/
/opt/genestack-observability/alerts/recording/
```

Deploy or update those rules independently of the `kube-prometheus-stack` release:

```shell
/opt/genestack/bin/install-observability.sh prometheus-rules
```

!!! info "Talos-only"

    Prometheus node-exporter needs privileged host access on Talos.
    Skip this on Kubespray unless your cluster enforces the same restriction.

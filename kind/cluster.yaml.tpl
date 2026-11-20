# Template for all four clusters (ADR-0013): single control-plane node,
# default networking — kind puts every cluster on the shared "kind" podman
# network. __NAME__ is substituted by scripts/kind/clusters.sh.
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: __NAME__
nodes:
  - role: control-plane

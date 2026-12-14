# Log in to a ROSA HCP cluster with AWS IAM

The platform automatically configures AWS IAM login when it creates a hosted
cluster in a region with a login issuer. Existing clusters keep their current
authentication configuration. AWS IAM login uses the cluster's available
external OIDC provider slot.

Use an IAM user or assume a role in the AWS account that owns the cluster. The
Platform API checks whether that identity may obtain a token. Kubernetes RBAC
controls what the identity can do in the cluster.

## Grant access to the cluster

Create a policy through `POST /api/v0/authz/policies`. In this example,
`123456789012` is the cluster owner's AWS account, `us-east-1` is the region, and
`CLUSTER_UID` is the cluster's `metadata.uid`.

```cedar
permit(
  principal,
  action == Seaplane::Action::"ClusterAuthenticate",
  resource == Seaplane::Cluster::"123456789012/us-east-1/CLUSTER_UID"
);
```

Attach the policy to the IAM role through `POST /api/v0/authz/attachments`:

```json
{
  "policy": { "id": "cluster-login", "type": "custom" },
  "principalArn": "arn:aws:iam::123456789012:role/Developers",
  "scope": "global"
}
```

The cluster creator also needs a Cedar grant. After the creator obtains a
token, the cluster maps the creator's identity to cluster-admin access. For
another role, a cluster administrator can grant read access with an RBAC
binding:

```sh
oc create clusterrolebinding developers-view \
  --clusterrole=view \
  --user='aws:arn:aws:iam::123456789012:role/Developers'
```

Use the pathless role ARN in Kubernetes RBAC. For example, a role created as
`arn:aws:iam::123456789012:role/engineering/Developers` is represented inside
the cluster as `aws:arn:aws:iam::123456789012:role/Developers`. For a Cedar
attachment, use the role's IAM ARN.

## Configure kubectl or oc

Use a version of the ROSA CLI with Platform API v2 support. Generate the
kubeconfig with a principal permitted to describe the cluster:

```sh
rosa cluster kubeconfig --cluster my-cluster \
  --seaplane-url https://REGIONAL_PLATFORM_API \
  --profile my-aws-profile > my-cluster.kubeconfig
kubectl --kubeconfig my-cluster.kubeconfig get namespaces
```

The kubeconfig runs `rosa cluster token` as an exec credential plugin. Keep
`rosa` on your `PATH` and your AWS profile able to obtain credentials. The
plugin requests a token for this cluster and passes it to Kubernetes. Tokens
expire within 15 minutes.

To stop new tokens, remove the Cedar attachment. To revoke an RBAC grant,
remove the binding in the cluster. A previously issued token remains valid
until its expiry.

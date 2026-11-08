# harness/aws — AWS test fleet

Real-cloud fleet for the latency spike (#2) and the real-cloud e2e (#7),
in **us-east-2** next to the existing `rosa-vpc` (10.0.0.0/16, ROSA HCP
cluster). These scripts run on the **host** with the `scuppett-dev`
profile, not in the devcontainer.

| Script | What it owns |
|---|---|
| `network.sh` | one VPC + one bastion/NAT instance per fleet member |

## Layout

| Member | VPC CIDR | Stacks |
|---|---|---|
| `mgmt` | 10.20.0.0/16 | `eqo-mgmt-vpc`, `eqo-mgmt-bastion` |
| `dp1` | 10.21.0.0/16 | `eqo-dp1-vpc`, `eqo-dp1-bastion` |
| `dp2` | 10.22.0.0/16 | `eqo-dp2-vpc`, `eqo-dp2-bastion` |
| `dp3` | 10.23.0.0/16 | `eqo-dp3-vpc`, `eqo-dp3-bastion` |
| `dp4` | 10.24.0.0/16 | `eqo-dp4-vpc`, `eqo-dp4-bastion` |

Every VPC is a /16 inside 10.0.0.0/8, disjoint from `rosa-vpc`, so a
single `10.0.0.0/8` route per route table reaches the whole fleet over a
Transit Gateway. `network.sh create` refuses a CIDR already used by
another VPC.

Each VPC is `cfn/vpc.yaml` with 3 AZs of /20 public and /20 private
subnets, NAT gateways off, and the free S3 gateway endpoint. Each bastion
is `cfn/bastion.yaml` in NAT-instance mode (t4g.small, Elastic IP, SSM
Session Manager only, no inbound SSH): it adds `0.0.0.0/0 -> instance` to
the VPC's three private route tables. This is the same pair as
`rosa-vpc` + `bastion`.

## Usage

    harness/aws/network.sh create            # all members, idempotent
    harness/aws/network.sh create dp1 dp2    # selected members
    harness/aws/network.sh status            # stacks, bastion state, NAT routes
    harness/aws/network.sh destroy dp4       # bastion stack, then VPC stack

`status` checks that every private route table's default route targets
that VPC's bastion (`NAT ok`).

Reach a bastion with
`aws ssm start-session --profile scuppett-dev --region us-east-2 --target <instance>`
(the `SsmSessionCommand` output of each bastion stack).

## Templates

`cfn/vpc.yaml` and `cfn/bastion.yaml` are vendored unmodified from
[cuppett/aws-cloudformation-examples](https://github.com/cuppett/aws-cloudformation-examples)
at commit `ee7029bcf782d4059a2315ff5cbb5ef553309135`:

| File | sha256 |
|---|---|
| `cfn/vpc.yaml` | `cc0033e6abbbda0c3756873993dff9b118150a0858ee9401f10768af43fff845` |
| `cfn/bastion.yaml` | `d834800660264a5e1c1ce2f7cf8ffdc27ecf375c33fe00087a3d870b65a8bcc7` |

Re-vendor by copying from a newer commit and updating this table; both
pass `cfn-lint` 1.60.0.

## Cost

Per member: one t4g.small ($0.0168/hr) plus its Elastic IPv4 address
($0.005/hr). The S3 gateway endpoint is free. Interface endpoints are off,
as in `rosa-vpc`; enabling SSM + ECR endpoints in `params.env` would add
$0.15/hr per VPC.

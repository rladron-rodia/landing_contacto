#!/bin/bash
# diag-https.sh — Fase 1 de docs/PLAN-HTTPS.md. SOLO LECTURA: no modifica nada en AWS.
# Uso:  ./scripts/diag-https.sh      (escribe docs/diag-https.txt)
set -uo pipefail
[ -f "$HOME/aws-monou-migration/monou-vars.sh" ] && source "$HOME/aws-monou-migration/monou-vars.sh" 2>/dev/null
export AWS_PROFILE="${AWS_PROFILE:-monou-prod}" AWS_REGION="${AWS_REGION:-us-east-1}" AWS_PAGER=""
cd "$(dirname "${BASH_SOURCE[0]}")/.."
OUT=docs/diag-https.txt
CERT=arn:aws:acm:us-east-1:325907670798:certificate/82230df2-4bb4-4961-81c6-8b241e30c002
DIST=${DIST_ID:-E1XWJ852NOX2OQ}
{
echo "== diag-https $(date -u +%FT%TZ) =="
echo; echo "## 1. Respuesta http/https por dominio"
for h in monoulabs.ai www.monoulabs.ai api.monoulabs.ai vvr.monoulabs.ai; do
  for s in http https; do
    printf "%-28s -> " "$s://$h"
    curl -s -o /dev/null -m 25 -w "%{http_code}  redirect=%{redirect_url}  %{time_total}s\n" "$s://$h/" || echo "sin respuesta"
  done
done
printf "%-28s -> " "api /api/health"; curl -s -m 25 -w "  [%{http_code}]\n" https://api.monoulabs.ai/api/health | head -c 300; echo
echo; echo "## 2. Cabeceras de la landing"
curl -sI -m 20 https://monoulabs.ai/ | grep -i -E '^(HTTP|strict-transport|server|x-cache|via|cache-control)'
echo; echo "## 3. DNS"
for h in monoulabs.ai www.monoulabs.ai api.monoulabs.ai vvr.monoulabs.ai; do echo "$h: $(dig +short $h | tr '\n' ' ')"; done
echo; echo "## 4. TLS del endpoint VVR"
echo | openssl s_client -connect vvr.monoulabs.ai:443 -servername vvr.monoulabs.ai 2>/dev/null | openssl x509 -noout -subject -issuer -enddate 2>&1 | head -8
echo; echo "## 5. Certificado ACM"
aws acm describe-certificate --certificate-arn "$CERT" --query 'Certificate.{SANs:SubjectAlternativeNames,Status:Status,NotAfter:NotAfter,Renewal:RenewalEligibility,InUseBy:InUseBy}' --output json 2>&1
echo; echo "## 6. CloudFront $DIST"
aws cloudfront get-distribution-config --id "$DIST" --query 'DistributionConfig.{Aliases:Aliases.Items,DefaultPolicy:DefaultCacheBehavior.ViewerProtocolPolicy,OtherPolicies:CacheBehaviors.Items[].[PathPattern,ViewerProtocolPolicy],MinTLS:ViewerCertificate.MinimumProtocolVersion,Cert:ViewerCertificate.ACMCertificateArn,HeadersPolicy:DefaultCacheBehavior.ResponseHeadersPolicyId,WAF:WebACLId}' --output json 2>&1
echo; echo "## 7. Route 53"
ZONE=$(aws route53 list-hosted-zones-by-name --dns-name monoulabs.ai --query 'HostedZones[0].Id' --output text 2>/dev/null)
echo "zone: $ZONE"
aws route53 list-resource-record-sets --hosted-zone-id "$ZONE" --query "ResourceRecordSets[?Type=='A'||Type=='AAAA'||Type=='CNAME'].[Name,Type,AliasTarget.DNSName,ResourceRecords[0].Value]" --output text 2>&1
echo; echo "## 8. ALB / backend"
TG=$(aws elbv2 describe-target-groups --names monou-backend-tg --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null)
aws elbv2 describe-target-health --target-group-arn "$TG" --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State,TargetHealth.Reason,TargetHealth.Description]' --output text 2>&1
LB=$(aws elbv2 describe-load-balancers --names monou-alb --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null)
aws elbv2 describe-listeners --load-balancer-arn "$LB" --query 'Listeners[].[Port,Protocol,DefaultActions[0].Type,SslPolicy]' --output text 2>&1
aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names monou-backend-asg --query 'AutoScalingGroups[0].{Desired:DesiredCapacity,Min:MinSize,Max:MaxSize,Instances:Instances[].[InstanceId,LifecycleState,HealthStatus]}' --output json 2>&1
} > "$OUT" 2>&1
echo "Listo: $OUT ($(wc -l < "$OUT") líneas)"

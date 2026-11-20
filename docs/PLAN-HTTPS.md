# Plan: HTTPS forzado y certificado en AWS — monoulabs.ai

Fecha: 2026-11-20 · Estado: diagnóstico hecho; pendientes backend, HSTS y auto-instalación.

## Problema reportado

- `http://monoulabs.ai` (sin "s") devuelve error 500 en vez de redirigir a https. Reportado por la revisión externa; pendiente de confirmar con curl.
- `https://api.monoulabs.ai/api/health` devuelve 502 (confirmado 2026-11-20).
- `vvr.monoulabs.ai` no responde como página web (es un endpoint WSS; hay que confirmar que el handshake TLS funciona).

## Lo que ya existe (según AWS-DEPLOY.md)

- Certificado ACM wildcard en us-east-1 (`…/82230df2-4bb4-4961-81c6-8b241e30c002`).
- CloudFront `E1XWJ852NOX2OQ` + WAF `monou-waf-cloudfront` sirviendo la landing desde S3.
- ALB `monou-alb` con HTTPS:443 y redirect HTTP→HTTPS para la API.
- DNS en Route 53.

No hace falta emitir un certificado nuevo salvo que el paso 1 muestre que el actual no cubre algún nombre.

## Resultado del diagnóstico (2026-11-20, ver `docs/diag-https.txt`)

- **HTTPS ya está bien configurado.** http redirige con 301 a https en ápex, www y api; vvr con 308. El "error 500" reportado no se reproduce.
- **Certificado:** cubre `monoulabs.ai` y `*.monoulabs.ai`, estado ISSUED, vence 2027-04-23, renovación automática elegible. En uso por CloudFront y el ALB. No hace falta emitir otro.
- **CloudFront:** `redirect-to-https`, TLS mínimo `TLSv1.2_2021`, aliases ápex + www. **Falta HSTS** (sin response headers policy).
- **502 de la API:** el target `i-0caffb9a6d10e6f62` está `unhealthy`. No es la instancia documentada (`i-0dd84a9059f047b53`): el ASG la reemplazó y la app se despliega a mano por SSM, así que lo más probable es que la instancia nueva no tenga el backend instalado.
- **vvr:** TLS responde; el 404 en la raíz es normal para un endpoint de ingesta.

Con esto, las fases 2b y la mayor parte de la 2 no aplican. Queda: (a) redeploy del backend, (b) HSTS, (c) evitar que un reemplazo del ASG vuelva a dejar la API caída.

## Fase 1 — Diagnóstico (solo lectura, ~15 min)

```bash
source ~/aws-monou-migration/monou-vars.sh   # AWS_PROFILE=monou-prod

# 1. Qué responde hoy cada nombre por http y https
for h in monoulabs.ai www.monoulabs.ai api.monoulabs.ai vvr.monoulabs.ai; do
  for s in http https; do printf "%s://%s -> " $s $h; curl -s -o /dev/null -m 20 -w "%{http_code} %{redirect_url}\n" $s://$h/; done
done

# 2. Nombres que cubre el certificado (debe incluir monoulabs.ai Y *.monoulabs.ai)
aws acm describe-certificate --region us-east-1 \
  --certificate-arn arn:aws:acm:us-east-1:325907670798:certificate/82230df2-4bb4-4961-81c6-8b241e30c002 \
  --query 'Certificate.{SANs:SubjectAlternativeNames,Status:Status,Renewal:RenewalEligibility,NotAfter:NotAfter}'

# 3. Política de protocolo y aliases de CloudFront
aws cloudfront get-distribution-config --id E1XWJ852NOX2OQ \
  --query 'DistributionConfig.{Aliases:Aliases.Items,Policy:DefaultCacheBehavior.ViewerProtocolPolicy,TLS:ViewerCertificate.MinimumProtocolVersion}'

# 4. A dónde apunta cada registro DNS
aws route53 list-resource-record-sets --hosted-zone-id <ZONE_ID> \
  --query "ResourceRecordSets[?contains(Name,'monoulabs.ai')].[Name,Type,AliasTarget.DNSName]" --output table

# 5. Salud del backend (causa del 502)
aws elbv2 describe-target-health --target-group-arn <TG_ARN>
```

Qué buscar:

| Síntoma | Causa probable | Arreglo |
|---|---|---|
| `http://monoulabs.ai` → 500/403 | `ViewerProtocolPolicy` distinto de `redirect-to-https`, o regla WAF que bloquea el puerto 80 | Fase 2 |
| `www` sin respuesta o con error de certificado | `www` no está en Aliases de CloudFront o no tiene registro DNS | Fase 2 |
| SANs sin el ápex `monoulabs.ai` | Un wildcard no cubre el dominio raíz | Fase 2b (certificado nuevo) |
| Target `unhealthy` en el ALB | gunicorn caído o la instancia fue reemplazada por el ASG sin desplegar la app | Fase 3 |

## Fase 2 — Forzar HTTPS en la landing (CloudFront)

1. `ViewerProtocolPolicy = redirect-to-https` en el default behavior y en cualquier behavior adicional.
2. `MinimumProtocolVersion = TLSv1.2_2021`.
3. Aliases: `monoulabs.ai` y `www.monoulabs.ai`, ambos con registro A/AAAA alias en Route 53 hacia la distribución.
4. Response headers policy con HSTS: `max-age=31536000; includeSubDomains` (sin `preload` hasta validar un mes).
5. Revisar que ninguna regla del WAF responda distinto según protocolo.

Cambio sin downtime: se aplica con `aws cloudfront update-distribution` y propaga en 5–10 min. Rollback: volver a aplicar la config anterior (guardar el JSON de `get-distribution-config` antes de tocar).

### Fase 2b — Solo si el certificado no cubre algún nombre

Solicitar en ACM (us-east-1, validación DNS) un certificado con `monoulabs.ai` + `*.monoulabs.ai`, crear los CNAME de validación en Route 53, esperar `ISSUED`, y asociarlo a CloudFront y al listener 443 del ALB. ACM lo renueva solo mientras los CNAME de validación sigan en la zona.

## Fase 3 — API y VVR

- **api.monoulabs.ai (502):** decidir primero si sigue vivo. La landing ya usa `internal.monou.gg`, pero `admin/app.js`, las páginas de invitación/reset y los loaders caen a `api.monoulabs.ai` cuando no hay meta `api-base`. Si se conserva: revisar target health, `systemctl status monou-backend` vía SSM y redeploy con `./deploy.sh`. Si se retira: quitar el fallback del código y borrar el registro DNS.
- **vvr.monoulabs.ai:** confirmar que el listener que atiende `wss://…/ingest` usa un certificado válido (`openssl s_client -connect vvr.monoulabs.ai:443 -servername vvr.monoulabs.ai`) y que el puerto 80 redirige o está cerrado.

## Fase 4 — Verificación

- Repetir el bucle curl de la Fase 1: todo http debe dar 301 a https; todo https, 200.
- SSL Labs (ssllabs.com/ssltest) con nota A o superior para ápex, www y api.
- Cabecera `strict-transport-security` presente en `curl -sI https://monoulabs.ai/`.
- Alarma de CloudWatch sobre `DaysToExpiry` del certificado (< 30 días) al topic SNS de la Fase 9.

## Orden y tiempos

| Paso | Tiempo | Riesgo |
|---|---|---|
| Fase 1 diagnóstico | 15 min | Ninguno (solo lectura) |
| Fase 2 CloudFront | 30 min + propagación | Bajo, rollback inmediato |
| Fase 2b certificado nuevo | 30–60 min | Bajo |
| Fase 3 API/VVR | Depende de la causa del 502 | Medio |
| Fase 4 verificación | 15 min | Ninguno |

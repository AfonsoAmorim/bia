#!/bin/bash
# shellcheck disable=SC2016  # crases são literais do JMESPath (--query), não substituição de comando
#
# ecs-manager.sh — Build, deploy, rollback e listagem de versões no ECS/ECR.
#
# Uso:
#   ./scripts/ecs/unix/ecs-manager.sh deploy [<commit-hash>]   build + push + deploy (padrão: commit atual)
#   ./scripts/ecs/unix/ecs-manager.sh list                     lista revisões da task definition com imagem e data
#   ./scripts/ecs/unix/ecs-manager.sh rollback <revision>      volta o service para a revisão informada
#
# Variáveis configuráveis (sobrescreva antes de chamar o script):
#   CLUSTER      Nome do cluster ECS         (padrão: cluster-bia)
#   SERVICE      Nome do service ECS         (padrão: service-bia)
#   TASK_FAMILY  Família da task definition  (padrão: task-def-bia)
#   CONTAINER    Nome do container           (padrão: bia)
#   REPO         Nome do repositório no ECR  (padrão: bia)
#   REGION       Região AWS                  (padrão: us-east-1)
#
# Para usar com o ambiente ALB:
#   CLUSTER=cluster-bia-alb SERVICE=service-bia-alb TASK_FAMILY=task-def-bia-alb ./ecs-manager.sh deploy

set -euo pipefail

# ─── Configuração ────────────────────────────────────────────────────────────
CLUSTER="${CLUSTER:-cluster-bia-alb}"
SERVICE="${SERVICE:-service-bia-alb}"
TASK_FAMILY="${TASK_FAMILY:-task-def-bia-alb}"
CONTAINER="${CONTAINER:-bia}"
REPO="${REPO:-bia}"
REGION="${REGION:-us-east-1}"

export AWS_DEFAULT_REGION="$REGION"

# ─── Helpers ─────────────────────────────────────────────────────────────────

# Retorna o URI base do ECR (sem repo e tag)
ecr_registry() {
  local account
  account=$(aws sts get-caller-identity --query Account --output text)
  echo "${account}.dkr.ecr.${REGION}.amazonaws.com"
}

# Retorna a task definition ARN atual do service
task_def_atual() {
  aws ecs describe-services \
    --cluster "$CLUSTER" \
    --services "$SERVICE" \
    --query 'services[0].taskDefinition' \
    --output text
}

# Registra nova revisão da task definition trocando apenas a imagem do container
registrar_task_def() {
  local imagem=$1 tmp_file
  tmp_file=$(mktemp)

  aws ecs describe-task-definition \
    --task-definition "$(task_def_atual)" \
    --query taskDefinition \
    --output json \
    | jq \
        --arg img "$imagem" \
        --arg c   "$CONTAINER" \
        '(.containerDefinitions[] | select(.name == $c) | .image) = $img
         | del(.taskDefinitionArn, .revision, .status, .requiresAttributes,
               .compatibilities, .registeredAt, .registeredBy, .deregisteredAt)' \
    > "$tmp_file"

  aws ecs register-task-definition \
    --cli-input-json "file://$tmp_file" \
    --query 'taskDefinition.taskDefinitionArn' \
    --output text

  rm -f "$tmp_file"
}

# Atualiza o service e acompanha até COMPLETED ou FAILED
atualizar_service() {
  local task_def=$1 deploy_id estado motivo

  echo ">> Atualizando $SERVICE para ${task_def##*/}"
  deploy_id=$(aws ecs update-service \
    --cluster "$CLUSTER" \
    --service  "$SERVICE" \
    --task-definition "$task_def" \
    --query 'service.deployments[?status==`PRIMARY`].id | [0]' \
    --output text)

  echo ">> Acompanhando deploy $deploy_id — Ctrl+C cancela o acompanhamento (o deploy continua)"
  while true; do
    read -r estado motivo < <(aws ecs describe-services \
      --cluster "$CLUSTER" \
      --services "$SERVICE" \
      --query "services[0].deployments[?id=='$deploy_id'] | [0].[rolloutState, rolloutStateReason]" \
      --output text)

    echo "   $(date '+%H:%M:%S') $estado"

    case $estado in
      COMPLETED)
        echo ">> Deploy concluído com sucesso."
        return 0
        ;;
      FAILED)
        echo "!! Deploy FALHOU: $motivo"
        return 1
        ;;
      None|"")
        echo "!! O deploy saiu da lista (foi substituído por outro). Use 'list' para verificar."
        return 1
        ;;
    esac

    sleep 15
  done
}

# ─── Comandos ────────────────────────────────────────────────────────────────

cmd_deploy() {
  local hash imagem registry

  # Usa o hash passado como argumento ou captura o HEAD atual
  if [ -n "${1:-}" ]; then
    hash=$1
    # Normaliza para 7 caracteres se for hash longo
    hash=$(git rev-parse --short=7 "$hash" 2>/dev/null || echo "$hash")
  else
    hash=$(git rev-parse --short=7 HEAD)
  fi

  # Avisa se houver mudanças não commitadas
  if [ -n "$(git status --porcelain)" ] && [ -z "${1:-}" ]; then
    echo "!! Existem alterações não commitadas. A imagem será tagueada como $hash (HEAD atual)."
    if [ -t 0 ]; then
      read -r -p "   Continuar mesmo assim? [s/N] " resposta
      [[ "$resposta" =~ ^[sS]$ ]] || { echo "Abortado."; exit 1; }
    else
      echo "   (stdin não interativo — continuando automaticamente)"
    fi
  fi

  registry=$(ecr_registry)
  imagem="${registry}/${REPO}:${hash}"

  echo ">> Login no ECR"
  aws ecr get-login-password | docker login --username AWS --password-stdin "$registry"

  echo ">> Build da imagem: $imagem"
  # linux/amd64: necessário quando o build roda em Mac ARM para garantir compatibilidade com EC2 x86 do cluster
  docker build --platform linux/amd64 -t "$imagem" "$(git rev-parse --show-toplevel)"

  echo ">> Push da imagem: $imagem"
  docker push "$imagem"

  echo ">> Registrando nova revisão da task definition ($TASK_FAMILY)"
  nova_task_def=$(registrar_task_def "$imagem")
  echo "   Nova revisão: ${nova_task_def##*/}"

  atualizar_service "$nova_task_def"
}

cmd_list() {
  echo ">> Revisões ativas de $TASK_FAMILY:"
  echo ""

  aws ecs list-task-definitions \
    --family-prefix "$TASK_FAMILY" \
    --sort DESC \
    --query 'taskDefinitionArns' \
    --output text \
  | tr '\t' '\n' \
  | while read -r arn; do
      local rev imagem data_registro
      rev="${arn##*:}"
      read -r imagem data_registro < <(aws ecs describe-task-definition \
        --task-definition "$arn" \
        --query "taskDefinition.[containerDefinitions[?name=='${CONTAINER}'].image | [0], registeredAt]" \
        --output text)
      printf "  Revisão %-4s | %s | %s\n" "$rev" "$data_registro" "$imagem"
    done

  echo ""
  # Marca qual revisão está em uso
  atual="${TASK_FAMILY}:$(task_def_atual | awk -F: '{print $NF}')"
  echo ">> Em uso: $atual"
}

cmd_rollback() {
  local revisao=${1:-}

  if [ -z "$revisao" ]; then
    echo "!! Informe o número da revisão. Use 'list' para ver as disponíveis."
    echo "   Uso: $0 rollback <número>"
    exit 1
  fi

  local arn="${TASK_FAMILY}:${revisao}"

  # Confirma que a revisão existe
  aws ecs describe-task-definition --task-definition "$arn" > /dev/null 2>&1 \
    || { echo "!! Revisão $arn não encontrada. Use 'list' para ver as disponíveis."; exit 1; }

  local imagem
  imagem=$(aws ecs describe-task-definition \
    --task-definition "$arn" \
    --query "taskDefinition.containerDefinitions[?name=='${CONTAINER}'].image | [0]" \
    --output text)

  echo ">> Rollback para $arn (imagem: $imagem)"
  atualizar_service "$arn"
}

# ─── Roteamento ──────────────────────────────────────────────────────────────

case "${1:-}" in
  deploy)
    cmd_deploy "${2:-}"
    ;;
  list)
    cmd_list
    ;;
  rollback)
    cmd_rollback "${2:-}"
    ;;
  *)
    echo "Uso:"
    echo "  $0 deploy [<commit-hash>]   build + push + deploy (padrão: commit atual)"
    echo "  $0 list                     lista revisões da task definition"
    echo "  $0 rollback <revision>      volta o service para a revisão informada"
    echo ""
    echo "Variáveis de ambiente:"
    echo "  CLUSTER=$CLUSTER"
    echo "  SERVICE=$SERVICE"
    echo "  TASK_FAMILY=$TASK_FAMILY"
    echo "  CONTAINER=$CONTAINER"
    echo "  REPO=$REPO"
    echo "  REGION=$REGION"
    exit 1
    ;;
esac

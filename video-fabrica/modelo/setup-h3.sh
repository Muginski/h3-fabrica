#!/usr/bin/env bash
# ============================================================
# SETUP CAIXA H3 — MiniMax H3 Character Swap (ComfyUI local)
# Rodar na raiz de um pod GPU Linux (CUDA, >=24GB VRAM: 4090/A5000/A6000)
# Uso: bash setup-h3.sh     (idempotente — pode rodar de novo)
#
# O que monta:
#   1. ComfyUI + dependências CUDA
#   2. Nodes custom (VHS, KJNodes, MiniMax H3)
#   3. Todos os pesos públicos (base H3 + LoRas) — ~45 GB
#   4. Fluxo piloto + insumos na pasta input/
#   5. Servidor no ar em http://<ip-do-pod>:8188
# ============================================================
set -euo pipefail
# 2026-11-29e: RAIZ em /workspace (volume PERSISTENTE do pod) — sobrevive a stop/restart;
# cai p/ /root se /workspace não existir. Progresso com carimbo de hora no log.
ROOT="/workspace"
[ -d "$ROOT" ] || ROOT="/root"
ts() { date -u +"%H:%M:%S"; }
cd "$ROOT"

echo "=== [1/5] ComfyUI ==="
if [ ! -d ComfyUI ]; then
  git clone https://github.com/comfyanonymous/ComfyUI.git
fi
cd ComfyUI
# v7 (2026-11-29g): venv obrigatório — pip do sistema do Ubuntu 24.04 trava em PEP 668
[ -d .venv ] || python3 -m venv .venv
PY="$PWD/.venv/bin/python"
"$PY" -m pip install --upgrade pip --retries 5 --timeout 60
"$PY" -m pip install -r requirements.txt --retries 5 --timeout 60
# v9: torch explicitamente ANTES de requirements — evita duplo download se o index já satisfizer
"$PY" -m pip install torch torchvision torchaudio --index-url https://download.pytorch.org/whl/cu130 --retries 5 --timeout 60

echo "=== [2/5] Nodes custom ==="
mkdir -p custom_nodes && cd custom_nodes
[ -d ComfyUI-VideoHelperSuite ] || git clone https://github.com/Kosinkadink/ComfyUI-VideoHelperSuite
[ -d ComfyUI-KJNodes ]          || git clone https://github.com/kijai/ComfyUI-KJNodes
# v9: instalar requisitos dos nodes (antes só clonava — nodes quebrariam em runtime)
cd "$ROOT/ComfyUI/custom_nodes"
for n in ComfyUI-VideoHelperSuite ComfyUI-KJNodes; do
  [ -f "$n/requirements.txt" ] && "$PY" -m pip install -r "$n/requirements.txt" --retries 5 --timeout 60 || echo "  AVISO req falhou em $n"
done
# RESOLVIDO (2026-11-29, docs.comfy.org/tutorials/video/minimax/minimax-h3):
# os nós MiniMaxH3* (ReferenceToVideo, SigmaShift, MemoryEfficientSageAttentionPatch,
# ModelAttentionBackend, BlockSparseAttention, ResolutionSelector) já VÊM NO CORE
# do ComfyUI desde a 0.30/0.35 — não há repo separado. git clone main cobre.
# sageattention é opcional (acelera; sem ele o patch cai em fallback):
"$PY" -m pip install sageattention || true
cd "$ROOT/ComfyUI"

echo "=== [3/5] Pesos (~45 GB) ==="
HF="https://huggingface.co/Comfy-Org/MiniMax-H3/resolve/main"
dl() { # dl <url> <destino relativo dentro de models/> — v9: retoma parcial (-C -)
  d="$ROOT/ComfyUI/models/$2"; mkdir -p "$(dirname "$d")"
  [ -f "$d" ] && { echo "  ok já existe: $2"; return; }
  echo "  baixando: $2"
  curl -L --fail --retry 5 --continue-at - -o "$d.part" "$1" && mv "$d.part" "$d"
}
# v8 (2026-11-29h): os dois pesos grandes descem EM PARALELO (~10min de ganho)
dl "$HF/diffusion_models/minimax_h3_ref2va_pruned_int8_convrot.safetensors" "diffusion_models/minimax_h3_ref2va_pruned_int8_convrot.safetensors" &  # 21 GB
P1=$!
dl "$HF/text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors" "text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors" &  # ~17 GB
P2=$!
wait "$P1"; wait "$P2"
dl "$HF/vae/minimax_h3_video_vae_fp16.safetensors"                          "vae/minimax_h3_video_vae_fp16.safetensors"
dl "$HF/vae/minimax_h3_audio_vae_fp32.safetensors"                          "vae/minimax_h3_audio_vae_fp32.safetensors"
# LoRas (nomes EXATOS como os fluxos esperam)
dl "https://huggingface.co/akatz-ai/MiniMax-H3-Character-Swap-LoRA/resolve/main/h3_character_swap_v1.5.safetensors" "loras/h3_character_swap_v1.5.safetensors"  # 155 MB
# Turbo LoRA — espelho público RunningHubAI; ao pilotar, conferir nome do arquivo no repo
# (fluxo espera: minimax_h3_ref2v_turbo_8step_v1.0_768p_comfyui_bf16.safetensors)
# Repo: https://huggingface.co/RunningHubAI/rh-minimax-h3-ref2v-turbo-8step-v1.0-768p-comfyui-bf16.safetensors-lora
curl -L --fail --retry 3 -o /tmp/turbo_probe.json "https://huggingface.co/api/models/RunningHubAI/rh-minimax-h3-ref2v-turbo-8step-v1.0-768p-comfyui-bf16.safetensors-lora" || true
F8=$(grep -o '"rfilename":"[^"]*safetensors"' /tmp/turbo_probe.json | head -1 | cut -d'"' -f4)
if [ -n "${F8:-}" ]; then
  dl "https://huggingface.co/RunningHubAI/rh-minimax-h3-ref2v-turbo-8step-v1.0-768p-comfyui-bf16.safetensors-lora/resolve/main/$F8" \
     "loras/minimax_h3_ref2v_turbo_8step_v1.0_768p_comfyui_bf16.safetensors"
else
  echo "  AVISO: arquivo da turbo LoRA não detectado via API — baixar manualmente p/ models/loras/"
fi

echo "=== [4/5] Fluxo + insumos ==="
IN="$ROOT/ComfyUI/input"; mkdir -p "$IN"
# v8: cópias tolerantes — BQT.mp4 pode vir depois via POST /upload/image na hora do render
[ -f "$ROOT/workflows/02_A_NATA_DO_GENJUTSU_H3_SWAP_TURBO_MAX_PREMIUM.json" ] && cp -f "$ROOT/workflows/02_A_NATA_DO_GENJUTSU_H3_SWAP_TURBO_MAX_PREMIUM.json" "$IN/" || echo "  AVISO: fluxo ausente"
[ -f "$ROOT/insumos/face-frontal.jpg" ] && cp -f "$ROOT/insumos/face-frontal.jpg" "$IN/" || echo "  AVISO: face ausente"
[ -f "$ROOT/insumos/clip-fonte.mp4" ] && cp -f "$ROOT/insumos/clip-fonte.mp4" "$IN/" || true
[ -f "$ROOT/insumos/BQT.mp4" ] && cp -f "$ROOT/insumos/BQT.mp4" "$IN/" || true

echo "=== [5/5] Subir servidor ==="
# Se um mini-servidor de log (cmd do pod) estiver segurando a 8188 durante o setup, solta agora:
[ -f /tmp/logsrv.pid ] && kill "$(cat /tmp/logsrv.pid)" 2>/dev/null; sleep 1
exec ./.venv/bin/python main.py --listen 0.0.0.0 --port 8188 --auto-launch 2>&1 | tee "$ROOT/comfy-server.log"
# Obs.: --auto-launch abre UI só c/ desktop; no pod, usar o port-forward do RunPod (8188)
# RAM: H3 int8 (21G) + encoder nvfp4 (~17G) NÃO cabem juntos em 24GB de uma vez —
# ComfyUI faz offload p/ RAM sistêmica; pod com >=64GB RAM evitam travas de velocidade.

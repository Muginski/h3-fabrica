#!/usr/bin/env bash
# ============================================================
# SETUP CAIXA H3 — v10 (2026-11-30) — imagem OFICIAL runpod/comfyui
# Diferença da v9: software JÁ VIEM ASSADO na imagem
#   - ComfyUI 0.45 + Manager + KJNodes em /opt/comfyui-baked (copiar p/ /workspace)
#   - torch/torchvision/torchaudio cu128 já instalados em python3 (sistema)
#   - ffmpeg no PATH (IMAGEIO_FFMPEG_EXE=/usr/bin/ffmpeg)
# Aqui faz SÓ: copiar ComfyUI pro volume persistente, clonar VHS + reqs,
# baixar os ~45 GB de pesos UMA vez (idempotente, resume parcial), subir :8188.
# Idempotente: todo restart reaproveita /workspace.
# ============================================================
set -euo pipefail
ROOT="/workspace"
[ -d "$ROOT" ] || ROOT="/root"
ts() { date -u +"%H:%M:%S"; }
cd "$ROOT"
PY=python3

echo "=== [0/5] ENV $(ts) ==="
df -h /workspace 2>/dev/null | tail -1 || true
nvidia-smi --query-gpu=name,memory.total --format=csv,noheader 2>/dev/null || echo "  AVISO nvidia-smi sem resposta"
"$PY" -c "import torch; print('  TORCH', torch.__version__, 'cuda', torch.version.cuda)" 2>/dev/null || echo "  AVISO torch ainda não importável"

echo "=== [1/5] ComfyUI $(ts) ==="
if [ -f ComfyUI/main.py ]; then
  echo "  ok já existe no volume: ComfyUI/main.py"
else
  rm -rf ComfyUI
  cp -a /opt/comfyui-baked ComfyUI
  echo "  copiado de /opt/comfyui-baked -> $ROOT/ComfyUI"
fi

echo "=== [2/5] Nodes custom $(ts) ==="
cd "$ROOT/ComfyUI/custom_nodes"
[ -d ComfyUI-KJNodes ] || { echo "  AVISO: KJNodes não veio assado na imagem"; git clone --depth 1 https://github.com/kijai/ComfyUI-KJNodes; }
[ -d ComfyUI-VideoHelperSuite ] || git clone --depth 1 https://github.com/Kosinkadink/ComfyUI-VideoHelperSuite
if [ -f ComfyUI-VideoHelperSuite/requirements.txt ]; then
  "$PY" -m pip install -r ComfyUI-VideoHelperSuite/requirements.txt \
    --constraint /opt/comfyui-runtime-constraints.txt --retries 5 --timeout 120 \
    || echo "  AVISO req VHS falhou (ffmpeg do sistema pode cobrir)"
fi
"$PY" -m pip install sageattention --retries 2 --timeout 120 || echo "  AVISO sageattention ausente (fallback de atenção ativa)"
cd "$ROOT/ComfyUI"

echo "=== [3/5] Pesos ~45GB $(ts) ==="
HF="https://huggingface.co/Comfy-Org/MiniMax-H3/resolve/main"
dl() { # dl <url> <destino relativo dentro de models/> — retoma parcial (-C -), idempotente
  d="$ROOT/ComfyUI/models/$2"; mkdir -p "$(dirname "$d")"
  if [ -f "$d" ]; then echo "  ok já existe: $2"; return; fi
  echo "  baixando: $2"
  curl -L --fail --retry 5 --continue-at - -o "$d.part" "$1" && mv "$d.part" "$d"
}
# os dois grandes EM PARALELO (~2x mais rápido); HF medido ~38 MB/s
dl "$HF/diffusion_models/minimax_h3_ref2va_pruned_int8_convrot.safetensors" "diffusion_models/minimax_h3_ref2va_pruned_int8_convrot.safetensors" & P1=$!
dl "$HF/text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors"        "text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors" & P2=$!
wait "$P1"; wait "$P2"
dl "$HF/vae/minimax_h3_video_vae_fp16.safetensors" "vae/minimax_h3_video_vae_fp16.safetensors"
dl "$HF/vae/minimax_h3_audio_vae_fp32.safetensors" "vae/minimax_h3_audio_vae_fp32.safetensors"
# LoRas (nomes EXATOS como os fluxos esperam)
dl "https://huggingface.co/akatz-ai/MiniMax-H3-Character-Swap-LoRA/resolve/main/h3_character_swap_v1.5.safetensors" "loras/h3_character_swap_v1.5.safetensors"
curl -L --fail --retry 3 -o /tmp/turbo_probe.json "https://huggingface.co/api/models/RunningHubAI/rh-minimax-h3-ref2v-turbo-8step-v1.0-768p-comfyui-bf16.safetensors-lora" || true
F8=$(grep -o '"rfilename":"[^"]*safetensors"' /tmp/turbo_probe.json | head -1 | cut -d'"' -f4)
if [ -n "${F8:-}" ]; then
  dl "https://huggingface.co/RunningHubAI/rh-minimax-h3-ref2v-turbo-8step-v1.0-768p-comfyui-bf16.safetensors-lora/resolve/main/$F8" \
     "loras/minimax_h3_ref2v_turbo_8step_v1.0_768p_comfyui_bf16.safetensors"
else
  echo "  AVISO: turbo LoRA não detectada via API — conferir models/loras/"
fi

echo "=== [4/5] Fluxo + insumos $(ts) ==="
U="https://raw.githubusercontent.com/Muginski/h3-fabrica/main/video-fabrica/modelo"
IN="$ROOT/ComfyUI/input"; mkdir -p "$IN"
curl -fsSL "$U/workflows/02_A_NATA_DO_GENJUTSU_H3_SWAP_TURBO_MAX_PREMIUM.json" -o "$IN/02_A_NATA_DO_GENJUTSU_H3_SWAP_TURBO_MAX_PREMIUM.json" || echo "  AVISO: fluxo ausente"
curl -fsSL "$U/insumos/face-frontal.jpg" -o "$IN/face-frontal.jpg" || echo "  AVISO: face ausente"
curl -fsSL "$U/insumos/BQT.mp4"          -o "$IN/BQT.mp4"          || echo "  AVISO: BQT ausente (dá pra enviar via POST /upload/image)"

echo "=== [5/5] Subir servidor $(ts) ==="
# solta o logsrv (http.server :8188 do cmd do pod) que segurava a porta durante o setup
[ -f /tmp/logsrv.pid ] && kill "$(cat /tmp/logsrv.pid)" 2>/dev/null || true
sleep 1
# loop de ressurreição: se o ComfyUI cair, volta em 10s em vez de travar o pod
( while true; do "$PY" main.py --listen 0.0.0.0 --port 8188; echo "  ($(ts)) ComfyUI caiu — reiniciando em 10s"; sleep 10; done ) 2>&1 | tee -a "$ROOT/comfy-server.log"

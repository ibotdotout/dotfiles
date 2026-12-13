# Ollama
# -- https://ollama.com/download
sudo pacman -S --needed ollama
sudo systemctl enable --now ollama

# Qwen3.5 35B-A3B (MoE: 34.7B total, ~3B active, Q4_K_M, 22GB)
# -- https://ollama.com/library/qwen3.5:35b-a3b
# -- multimodal (vision + tools + thinking), 256K context window
ollama pull qwen3.5:35b-a3b

ollama list
ollama run qwen3.5:35b-a3b

# Minimal policy for the OpenBao agent on the-freezer: it renders the
# AudioMuse-AI Postgres credentials for the media service user.
# Attach it to the-freezer's AppRole role (openbao-agent) next to
# openbao-agent-ssh-ca.
path "kv/data/media/audiomuse/postgres" {
  capabilities = ["read"]
}

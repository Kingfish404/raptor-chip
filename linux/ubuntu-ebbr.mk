# Shared signed cloud disk selection. Keep writable guest state outside the checkout.
UBUNTU_SERIES ?= 26.10
UBUNTU_BUILD ?= release
UBUNTU_STATE ?= $(HOME)/.local/share/raptor/ubuntu-$(UBUNTU_SERIES)
UBUNTU_SSH_PORT ?= 2222
ubuntu_image_args = --series "$(UBUNTU_SERIES)" --build "$(UBUNTU_BUILD)" \
	--work-dir "$(UBUNTU_STATE)" $(if $(UBUNTU_SSH_KEY),--ssh-key "$(UBUNTU_SSH_KEY)") \
	$(if $(EBBR_IMAGE),--image "$(EBBR_IMAGE)") \
	$(if $(EBBR_IMAGE_SHA256),--sha256 "$(EBBR_IMAGE_SHA256)") \
	$(if $(UBUNTU_KEYRING),--keyring "$(UBUNTU_KEYRING)")

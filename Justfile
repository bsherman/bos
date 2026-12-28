repo_image_name_styled := "bOS"
repo_image_name := "bos"
repo_name := "bsherman"
username := "bsherman"

# Image definitions now live in images.yaml (single source of truth).
# See `just list-images` and `just generate-ci-matrix`.
export SUDO_DISPLAY := if `if [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then echo true; fi` == "true" { "true" } else { "false" }
export SUDOIF := if `id -u` == "0" { "" } else if SUDO_DISPLAY == "true" { "sudo --askpass" } else { "sudo" }
export SET_X := if `id -u` == "0" { "1" } else { env('SET_X', '') }
export PODMAN := if path_exists("/usr/bin/podman") == "true" { env("PODMAN", "/usr/bin/podman") } else if path_exists("/usr/bin/docker") == "true" { env("PODMAN", "docker") } else { env("PODMAN", "exit 1 ; ") }
export PULL_POLICY := if PODMAN =~ "docker" { "missing" } else { "newer" }
chunkah_image := env("CHUNKAH_IMAGE", "quay.io/coreos/chunkah:v0.5.0")

# Use the spec-compliant merge anchor behavior to avoid warnings when using
# <<: anchors in images.yaml. This will become the default in late 2025.
YQ := "yq --yaml-fix-merge-anchor-to-spec"

# Bash function for recipes: run a command up to 3 times with a growing pause.
retry_function := '''
retry() {
    local attempt
    for attempt in 1 2 3; do
        if "$@"; then
            return 0
        fi
        if [[ "${attempt}" == "3" ]]; then
            return 1
        fi
        sleep "$((5 * attempt))"
    done
}
'''

[private]
default:
    @just --list

# List defined images (optionally filtered by flavor, e.g. `just list-images Server`)
[group('Image')]
list-images flavor="":
    #!/usr/bin/env bash
    if [[ -n "{{ flavor }}" ]]; then
        {{ YQ }} -r '.flavors["{{ flavor }}"][] | .tag' images.yaml
    else
        {{ YQ }} -r '.flavors[][] | .tag' images.yaml
    fi

# Generate the matrix JSON expected by GitHub Actions for a given flavor.
# With changed_only=true, include only variants whose signed published image
# does not record the current upstream manifest digest.
# Example: just generate-ci-matrix Server true
[group('CI')]
generate-ci-matrix flavor changed_only="false":
    #!/usr/bin/env bash
    set ${SET_X:+-x} -eou pipefail

    if [[ "{{ changed_only }}" != "true" && "{{ changed_only }}" != "false" ]]; then
        echo "changed_only must be true or false" >&2
        exit 1
    fi

    upstream_registry="${UPSTREAM_REGISTRY:-ghcr.io/ublue-os}"
    image_registry="${IMAGE_REGISTRY:-ghcr.io/bsherman}"
    image_name="${IMAGE_NAME:-bos}"
    cosign_key="${COSIGN_PUBLIC_KEY:-cosign.pub}"
    tmpdir="$(mktemp -d -t bos-ci-matrix.XXXXXXXXXX)"
    trap 'rm -rf "${tmpdir}"' EXIT

    declare -A upstream_digests=()
    resolved_digest=""

    {{ retry_function }}

    upstream_digest() {
        local base_image="$1"
        local base_tag="$2"
        local key="${base_image}:${base_tag}"
        local manifest_hash
        local manifest
        local attempt

        manifest_hash="$(sha256sum <<<"${key}" | cut -d ' ' -f 1)"
        manifest="${tmpdir}/${manifest_hash}"

        if [[ -n "${upstream_digests[${key}]:-}" ]]; then
            resolved_digest="${upstream_digests[${key}]}"
            return
        fi

        for attempt in 1 2 3; do
            : > "${manifest}"
            if skopeo inspect --raw \
                "docker://${upstream_registry}/${key}" > "${manifest}"
            then
                break
            fi
            if [[ "${attempt}" == "3" ]]; then
                echo "Unable to inspect upstream image ${upstream_registry}/${key}" >&2
                return 1
            fi
            sleep "$((5 * attempt))"
        done

        if [[ ! -s "${manifest}" ]]; then
            echo "Unable to inspect upstream image ${upstream_registry}/${key}" >&2
            return 1
        fi

        upstream_digests["${key}"]="sha256:$(sha256sum "${manifest}" | cut -d ' ' -f 1)"
        resolved_digest="${upstream_digests[${key}]}"
    }

    variant_needs_rebuild() {
        local image="$1"
        local multi_arch="$2"
        local base_digest="$3"
        local arch oci_arch label inspect_error label_file attempt inspected
        local -a arches=(x86_64)

        if [[ "${multi_arch}" == "true" ]]; then
            arches+=(aarch64)
        fi

        for arch in "${arches[@]}"; do
            case "${arch}" in
            x86_64)
                oci_arch=amd64
                ;;
            aarch64)
                oci_arch=arm64
                ;;
            esac

            inspect_error="${tmpdir}/${image}-${arch}.inspect-error"
            label_file="${tmpdir}/${image}-${arch}.label"
            inspected=false
            for attempt in 1 2 3; do
                : > "${label_file}"
                : > "${inspect_error}"
                if skopeo inspect --override-arch "${oci_arch}" \
                    --format '{{ '{{ index .Labels "org.opencontainers.image.base.digest" }}' }}' \
                    "docker://${image_registry}/${image_name}:${image}" \
                    > "${label_file}" 2>"${inspect_error}"
                then
                    label="$(< "${label_file}")"
                    inspected=true
                    break
                fi
                if [[ "${attempt}" != "3" ]]; then
                    sleep "$((5 * attempt))"
                fi
            done

            if [[ "${inspected}" != "true" ]]; then
                if grep -qiE \
                    'manifest unknown|name unknown|not found|no image found|status code: 404' \
                    "${inspect_error}"
                then
                    # A missing published image is expected for new variants.
                    return 0
                fi
                echo "Unable to inspect published image ${image}" >&2
                cat "${inspect_error}" >&2
                return 2
            fi

            if [[ "${label}" != "${base_digest}" ]]; then
                return 0
            fi
        done

        if ! retry cosign verify --new-bundle-format=false \
            --key "${cosign_key}" \
            "${image_registry}/${image_name}:${image}" >/dev/null
        then
            return 0
        fi

        return 1
    }

    entries=$({{ YQ }} -r '
        .flavors["{{ flavor }}"][]
        | select((.ci_enabled // false) == true)
        | [.tag, .base_image, (.base_tag // "stable"),
           ((.multi_arch // false) | tostring)]
        | @tsv
    ' images.yaml)

    result="[]"
    while IFS=$'\t' read -r tag base_image base_tag multi; do
        [[ -z "$tag" ]] && continue
        upstream_digest "${base_image}" "${base_tag}"
        base_digest="${resolved_digest}"

        if [[ "{{ changed_only }}" == "true" ]]; then
            if variant_needs_rebuild "${tag}" "${multi}" "${base_digest}"; then
                :
            else
                status=$?
                if [[ "${status}" == "1" ]]; then
                    echo "Skipping ${tag}; ${base_image}:${base_tag} is unchanged" >&2
                    continue
                fi
                exit "${status}"
            fi
        fi

        if [[ "$multi" == "true" ]]; then
            result=$(echo "$result" | jq -c \
                --arg img "$tag" \
                --arg base_digest "${base_digest}" \
                '. + [
                    {image: $img, arch: "x86_64", runner: "ubuntu-26.04", base_digest: $base_digest},
                    {image: $img, arch: "aarch64", runner: "ubuntu-26.04-arm", base_digest: $base_digest}
                ]')
        else
            result=$(echo "$result" | jq -c \
                --arg img "$tag" \
                --arg base_digest "${base_digest}" \
                '. + [{image: $img, arch: "x86_64", runner: "ubuntu-26.04", base_digest: $base_digest}]')
        fi
    done <<< "$entries"

    echo "$result"

# Check Just Syntax
[group('Just')]
check:
    #!/usr/bin/env bash
    find . -type f -name "*.just" | while read -r file; do
        echo "Checking syntax: $file"
        just --unstable --fmt --check -f $file
    done
    echo "Checking syntax: Justfile"
    just --unstable --fmt --check -f Justfile

# Fix Just Syntax
[group('Just')]
fix:
    #!/usr/bin/env bash
    find . -type f -name "*.just" | while read -r file; do
        echo "Checking syntax: $file"
        just --unstable --fmt -f $file
    done
    echo "Checking syntax: Justfile"
    just --unstable --fmt -f Justfile || { exit 1; }

# Cleanup
[group('Utility')]
clean:
    #!/usr/bin/env bash
    set -euox pipefail
    touch {{ repo_image_name }}_
    {{ SUDOIF }} find {{ repo_image_name }}_* -type d -exec chmod 0755 {} \;
    {{ SUDOIF }} find {{ repo_image_name }}_* -type f -exec chmod 0644 {} \;
    find {{ repo_image_name }}_* -maxdepth 0 -exec rm -rf {} \;
    rm -f output*.env changelog*.md version.txt previous.manifest.json

# Build Image
[group('Image')]
build image="bluefin" base_digest="":
    #!/usr/bin/env bash
    echo "::group:: Container Build Prep"
    set ${SET_X:+-x} -eou pipefail

    if ! {{ YQ }} -e '.flavors[][] | select(.tag == "{{ image }}")' images.yaml >/dev/null 2>&1; then
        echo "Error: Unknown image '{{ image }}'. Run 'just list-images' to see options."
        exit 1
    fi

    BASE_IMAGE=$({{ YQ }} -r '.flavors[][] | select(.tag == "{{ image }}") | .base_image' images.yaml)

    # Read build metadata from images.yaml (single source of truth)
    BASE_TAG=$({{ YQ }} -r '.flavors[][] | select(.tag == "{{ image }}") | .base_tag // "stable"' images.yaml)
    DNF=$({{ YQ }} -r '.flavors[][] | select(.tag == "{{ image }}") | .dnf // "dnf5"' images.yaml)

    # Note: For the ucore family, base_image and base_tag are read directly from images.yaml.
    # No extra swapping is needed after the rename.

    BASE_TAG_REF="${BASE_IMAGE}:${BASE_TAG}"
    if [[ -n "{{ base_digest }}" ]]; then
        if [[ ! "{{ base_digest }}" =~ ^sha256:[[:xdigit:]]{64}$ ]]; then
            echo "Error: Invalid base digest '{{ base_digest }}'." >&2
            exit 1
        fi
        BASE_DIGEST="{{ base_digest }}"
    else
        BASE_DIGEST="sha256:$(skopeo inspect --raw "docker://ghcr.io/ublue-os/${BASE_TAG_REF}" | sha256sum | cut -d ' ' -f 1)"
    fi
    BASE_REF="${BASE_IMAGE}@${BASE_DIGEST}"

    BUILD_ARGS=()
    TMPFILES=()
    cleanup_tmpfiles() {
        rm -f "${TMPFILES[@]}"
    }
    trap cleanup_tmpfiles EXIT

    case "{{ image }}" in
    "ucore"*)
        just verify-container "${BASE_REF}"
        fedora_version="$(skopeo inspect "docker://ghcr.io/ublue-os/${BASE_REF}" | jq -r '.Labels["org.opencontainers.image.version"]' | grep -oP '^(?:[[:alpha:]]+-)?\K[0-9]+')"
        ;;
    *)
        just verify-container "${BASE_REF}"
        inspect_json="$(mktemp -t inspect-{{ image }}.XXXXXXXXXX.json)"
        TMPFILES+=("${inspect_json}")
        skopeo inspect "docker://ghcr.io/ublue-os/${BASE_REF}" > "${inspect_json}"
        fedora_version="$(jq -r '.Labels["org.opencontainers.image.version"]' < "${inspect_json}" | grep -oP '^(?:[[:alpha:]]+-)?\K[0-9]+')"
        ;;
    esac

    VERSION="{{ image }}-${fedora_version}.$(date +%Y%m%d)"
    repotags_json="$(mktemp -t repotags.XXXXXXXXXX.json)"
    TMPFILES+=("${repotags_json}")
    skopeo list-tags docker://ghcr.io/{{ repo_name }}/{{ repo_image_name }} > "${repotags_json}"
    if [[ $(jq "any(.Tags[]; . == \"$VERSION\" or startswith(\"${VERSION}-\"))" < "${repotags_json}") == "true" ]]; then
        POINT="1"
        while jq -e "any(.Tags[]; . == \"$VERSION.$POINT\" or startswith(\"${VERSION}.${POINT}-\"))" < "${repotags_json}"
        do
            (( POINT++ ))
        done
    fi
    if [[ -n "${POINT:-}" ]]; then
        VERSION="${VERSION}.$POINT"
    fi
    BUILD_ARGS+=("--file" "Containerfile")
    BUILD_ARGS+=("--label" "org.opencontainers.image.title={{ repo_image_name_styled }}")
    BUILD_ARGS+=("--label" "org.opencontainers.image.version=$VERSION")
    BUILD_ARGS+=("--label" "org.opencontainers.image.description={{ repo_image_name }} is my OCI image built from ublue projects. It mainly extends them for my uses.")
    BUILD_ARGS+=("--label" "org.opencontainers.image.base.name=ghcr.io/ublue-os/${BASE_IMAGE}:${BASE_TAG}")
    BUILD_ARGS+=("--label" "org.opencontainers.image.base.digest=${BASE_DIGEST}")
    BUILD_ARGS+=("--build-arg" "IMAGE={{ image }}")
    BUILD_ARGS+=("--build-arg" "BASE_IMAGE=$BASE_IMAGE")
    BUILD_ARGS+=("--build-arg" "BASE_REF=$BASE_REF")
    BUILD_ARGS+=("--build-arg" "SET_X=${SET_X:-}")
    BUILD_ARGS+=("--build-arg" "VERSION=$VERSION")
    BUILD_ARGS+=("--build-arg" "DNF=$DNF")
    BUILD_ARGS+=("--tag" "localhost/{{ repo_image_name }}:{{ image }}")
    if [[ {{ PODMAN }} =~ podman ]]; then
        BUILD_ARGS+=("--pull=newer")
    elif [[ {{ PODMAN }} =~ docker ]]; then
        BUILD_ARGS+=("--pull=missing")
        if [[ "${TERM}" == "dumb" ]]; then
            BUILD_ARGS+=("--progress" "plain")
        fi
    fi
    echo "::endgroup::"

    echo "::group:: Container Build"
    if [[ -n "${GITHUB_TOKEN:-}" ]]; then
        BUILD_ARGS+=("--secret" "id=GITHUB_TOKEN,env=GITHUB_TOKEN")
    fi
    {{ PODMAN }} build "${BUILD_ARGS[@]}" .
    echo "::endgroup::"

    echo "::group:: Tag Image with Version"
    {{ PODMAN }} tag localhost/{{ repo_image_name }}:{{ image }} localhost/{{ repo_image_name }}:"${VERSION}"
    {{ PODMAN }} images
    echo "::endgroup::"

    {{ PODMAN }} rmi "ghcr.io/ublue-os/${BASE_REF}" || true

# Chunk Image
[group('Image')]
chunk image="bluefin":
    #!/usr/bin/env bash
    echo "::group:: Chunk Build Prep"
    set ${SET_X:+-x} -eou pipefail

    if [[ ! {{ PODMAN }} =~ podman ]]; then
        echo "Chunking only supported with podman. Exiting..."
        exit 0
    fi

    ID=$({{ PODMAN }} images --filter reference=localhost/{{ repo_image_name }}:{{ image }} --format "'{{ '{{.ID}}' }}'")

    if [[ -z "$ID" ]]; then
        just build {{ image }}
    fi

    OUT_NAME="{{ repo_image_name }}_{{ image }}"
    OUT_DIR="${CHUNK_OUTPUT_DIR:-$PWD}"
    mkdir -p "${OUT_DIR}"
    VERSION="$({{ PODMAN }} inspect localhost/{{ repo_image_name }}:{{ image }} | jq -r '.[]["Config"]["Labels"]["org.opencontainers.image.version"]')"
    CONFIG_JSON="${OUT_DIR}/${OUT_NAME}.config.json"
    OCI_ARCHIVE="${OUT_DIR}/${OUT_NAME}.oci"
    rm -f "${CONFIG_JSON}" "${OCI_ARCHIVE}"
    {{ PODMAN }} inspect localhost/{{ repo_image_name }}:{{ image }} | tee "${CONFIG_JSON}" >/dev/null
    echo "::endgroup::"

    echo "::group:: Chunk Image"
    {{ PODMAN }} run --rm \
        --pull={{ PULL_POLICY }} \
        --security-opt label=disable \
        --mount type=image,src=localhost/{{ repo_image_name }}:{{ image }},destination=/chunkah \
        --volume "${OUT_DIR}:/chunk-output" \
        --volume "${CONFIG_JSON}:/config.json:ro" \
        {{ chunkah_image }} \
        build \
        --config /config.json \
        --prune /sysroot/ \
        --max-layers 128 \
        --label ostree.commit- \
        --label ostree.final-diffid- \
        --tag localhost/{{ repo_image_name }}:{{ image }} \
        --output "/chunk-output/${OUT_NAME}.oci"
    echo "::endgroup::"

    echo "::group:: Cleanup"
    rm -f "${CONFIG_JSON}"
    printf '%s\n' "$VERSION" > version.txt
    chmod 0644 "${OCI_ARCHIVE}" version.txt || true
    {{ PODMAN }} rmi localhost/{{ repo_image_name }}:{{ image }}
    echo "::endgroup::"

# Load Chunked OCI into Podman and Tag
[group('Image')]
load-chunked-oci image="bluefin":
    #!/usr/bin/env bash
    echo "::group:: Load Chunked OCI"
    set ${SET_X:+-x} -eou pipefail
    OUT_DIR="${CHUNK_OUTPUT_DIR:-$PWD}"
    OCI_ARCHIVE="${OUT_DIR}/{{ repo_image_name }}_{{ image }}.oci"
    echo "Loading chunked OCI archive ${OCI_ARCHIVE} into Podman and applying tags"
    {{ PODMAN }} load --input "${OCI_ARCHIVE}"
    VERSION=$({{ PODMAN }} inspect localhost/{{ repo_image_name }}:{{ image }} | jq -r '.[]["Config"]["Labels"]["org.opencontainers.image.version"]')
    {{ PODMAN }} tag localhost/{{ repo_image_name }}:{{ image }} localhost/{{ repo_image_name }}:"${VERSION}"
    {{ PODMAN }} images
    rm -f "${OCI_ARCHIVE}" version.txt
    echo "::endgroup::"

# Get Tags
get-tags image="bluefin":
    #!/usr/bin/env bash
    set ${SET_X:+-x} -eou pipefail
    VERSION=$({{ PODMAN }} inspect {{ repo_image_name }}:{{ image }} | jq -r '.[]["Config"]["Labels"]["org.opencontainers.image.version"]')
    echo "{{ image }} $VERSION"

# Build ISO
[group('ISO')]
build-iso image="bluefin" ghcr="0" clean="0":
    #!/usr/bin/env bash
    set ${SET_X:+-x} -eou pipefail
    # Validate
    if ! {{ YQ }} -e '.flavors[][] | select(.tag == "{{ image }}")' images.yaml >/dev/null 2>&1; then
        echo "Error: Unknown image '{{ image }}'. Run 'just list-images' to see options."
        exit 1
    fi

    # Verify ISO Build Container
    just verify-container "build-container-installer" "ghcr.io/jasonn3" "https://raw.githubusercontent.com/JasonN3/build-container-installer/refs/heads/main/cosign.pub"

    mkdir -p {{ repo_image_name }}_build/{lorax_templates,flatpak-refs-{{ image }},output}
    printf '%s\n' \
        'append etc/anaconda/profile.d/fedora-kinoite.conf "\\n[User Interface]\\nhidden_spokes =\\n    PasswordSpoke"' \
        > {{ repo_image_name }}_build/lorax_templates/remove_root_password_prompt.tmpl

    # Build from GHCR or localhost
    if [[ "{{ ghcr }}" == "1" ]]; then
        IMAGE_FULL=ghcr.io/{{ repo_name }}/{{ repo_image_name }}:{{ image }}
        IMAGE_REPO=ghcr.io/{{ repo_name }}
        # Verify Container for ISO
        just verify-container "{{ repo_image_name }}:{{ image }}" "${IMAGE_REPO}" "https://raw.githubusercontent.com/{{ repo_name }}/{{ repo_image_name }}/refs/heads/main/cosign.pub"
        {{ PODMAN }} pull "${IMAGE_FULL}"
        TEMPLATES=(
            /github/workspace/{{ repo_image_name }}_build/lorax_templates/remove_root_password_prompt.tmpl
        )
    else
        IMAGE_FULL=localhost/{{ repo_image_name }}:{{ image }}
        IMAGE_REPO=localhost
        ID=$({{ PODMAN }} images --filter reference=${IMAGE_FULL} --format "'{{ '{{.ID}}' }}'")
        if [[ -z "$ID" ]]; then
            just build {{ image }}
        fi
        TEMPLATES=(
            /github/workspace/{{ repo_image_name }}_build/lorax_templates/remove_root_password_prompt.tmpl
        )
    fi

    # Check if ISO already exists. Remove it.
    if [[ -f "{{ repo_image_name }}_build/output/{{ image }}.iso" || -f "{{ repo_image_name }}_build/output/{{ image }}.iso-CHECKSUM" ]]; then
        rm -f {{ repo_image_name }}_build/output/{{ image }}.iso*
    fi

    # Load image into rootful podman
    if [[ "${UID}" -gt "0" && ! {{ PODMAN }} =~ docker ]]; then
        COPYTMP="$(mktemp -p "${PWD}" -d -t podman_scp.XXXXXXXXXX)"
        {{ SUDOIF }} TMPDIR="${COPYTMP}" {{ PODMAN }} image scp "${UID}"@localhost::"${IMAGE_FULL}" root@localhost::"${IMAGE_FULL}"
        rm -rf "${COPYTMP}"
    fi

    # Generate Flatpak List
    TEMP_FLATPAK_INSTALL_DIR="$(mktemp -d -p /tmp flatpak-XXXXX)"
    FLATPAK_REFS_DIR="{{ repo_image_name }}_build/flatpak-refs-{{ image }}"
    FLATPAK_REFS_DIR_ABS="$(realpath ${FLATPAK_REFS_DIR})"
    mkdir -p "${FLATPAK_REFS_DIR_ABS}"
    case "{{ image }}" in
    *"bazzite-gnome"*)
        FLATPAK_LIST_URL="https://raw.githubusercontent.com/ublue-os/bazzite/refs/heads/main/installer/gnome_flatpaks/flatpaks"
    ;;
    *"bazzite"*)
        FLATPAK_LIST_URL="https://raw.githubusercontent.com/ublue-os/bazzite/refs/heads/main/installer/kde_flatpaks/flatpaks"
    ;;
    *"bluefin"*)
        FLATPAK_LIST_URL="https://raw.githubusercontent.com/ublue-os/bluefin/refs/heads/main/bluefin_flatpaks/flatpaks"
    ;;
    esac
    curl -Lo "${FLATPAK_REFS_DIR_ABS}"/flatpaks.txt "${FLATPAK_LIST_URL}"
    ADDITIONAL_FLATPAKS=(
        app/com.discordapp.Discord/x86_64/stable
        app/com.spotify.Client/x86_64/stable
        app/org.gimp.GIMP/x86_64/stable
        app/org.libreoffice.LibreOffice/x86_64/stable
        app/org.prismlauncher.PrismLauncher/x86_64/stable
    )
    if [[ "{{ image }}" =~ bazzite-gnome ]]; then
        ADDITIONAL_FLATPAKS+=(app/org.gnome.World.PikaBackup/x86_64/stable)
    elif [[ "{{ image }}" =~ bluefin ]]; then
        ADDITIONAL_FLATPAKS+=(app/it.mijorus.gearlever/x86_64/stable)
    fi
    FLATPAK_REFS=()
    while IFS= read -r line; do
    FLATPAK_REFS+=("$line")
    done < "${FLATPAK_REFS_DIR}/flatpaks.txt"
    FLATPAK_REFS+=("${ADDITIONAL_FLATPAKS[@]}")
    echo "Flatpak refs: ${FLATPAK_REFS[*]}"
    # Generate installation script
    tee "${TEMP_FLATPAK_INSTALL_DIR}/install-flatpaks.sh"<<EOF
    mkdir -p /flatpak/flatpak /flatpak/triggers
    mkdir /var/tmp
    chmod -R 1777 /var/tmp
    flatpak config --system --set languages "*"
    flatpak remote-add --system flathub https://flathub.org/repo/flathub.flatpakrepo
    flatpak install --system -y flathub ${FLATPAK_REFS[@]}
    ostree refs --repo=\${FLATPAK_SYSTEM_DIR}/repo | grep '^deploy/' | grep -v 'org\.freedesktop\.Platform\.openh264' | sed 's/^deploy\///g' > /output/flatpaks-with-deps
    EOF
    # Create Flatpak List
    {{ SUDOIF }} {{ PODMAN }} run --rm --privileged \
    --entrypoint /bin/bash \
    -e FLATPAK_SYSTEM_DIR=/flatpak/flatpak \
    -e FLATPAK_TRIGGERS_DIR=/flatpak/triggers \
    -v "${FLATPAK_REFS_DIR_ABS}":/output \
    -v "${TEMP_FLATPAK_INSTALL_DIR}":/temp_flatpak_install_dir \
    "${IMAGE_FULL}" /temp_flatpak_install_dir/install-flatpaks.sh

    VERSION="$({{ SUDOIF }} {{ PODMAN }} inspect ${IMAGE_FULL} | jq -r '.[]["Config"]["Labels"]["org.opencontainers.image.version"]' | grep -oP '\K[0-9]+')"
    if [[ "{{ ghcr }}" == "1" && "{{ clean }}" == "1" ]]; then
        {{ SUDOIF }} {{ PODMAN }} rmi ${IMAGE_FULL}
    fi
    # list Flatpaks
    cat "${FLATPAK_REFS_DIR}"/flatpaks-with-deps
    #ISO Container Args
    iso_build_args=()
    if [[ "{{ ghcr }}" == "0" ]]; then
        iso_build_args+=(--volume "/var/lib/containers/storage:/var/lib/containers/storage")
    fi
    iso_build_args+=(--volume "${PWD}:/github/workspace/")
    iso_build_args+=(ghcr.io/jasonn3/build-container-installer:latest)
    iso_build_args+=(ADDITIONAL_TEMPLATES="${TEMPLATES[*]}")
    iso_build_args+=(ARCH="x86_64")
    iso_build_args+=(ENROLLMENT_PASSWORD="universalblue")
    iso_build_args+=(FLATPAK_REMOTE_REFS_DIR="/github/workspace/${FLATPAK_REFS_DIR}")
    iso_build_args+=(IMAGE_NAME="{{ repo_image_name }}")
    iso_build_args+=(IMAGE_REPO="${IMAGE_REPO}")
    iso_build_args+=(IMAGE_SIGNED="true")
    if [[ "{{ ghcr }}" == "0" ]]; then
        iso_build_args+=(IMAGE_SRC="containers-storage:${IMAGE_FULL}")
    fi
    iso_build_args+=(IMAGE_TAG="{{ image }}")
    iso_build_args+=(ISO_NAME="/github/workspace/{{ repo_image_name }}_build/output/{{ image }}.iso")
    iso_build_args+=(SECURE_BOOT_KEY_URL="https://github.com/ublue-os/akmods/raw/main/certs/public_key.der")
    iso_build_args+=(VARIANT="Kinoite")
    iso_build_args+=(VERSION="$VERSION")
    iso_build_args+=(WEB_UI="false")
    # Build ISO
    {{ SUDOIF }} {{ PODMAN }} run --rm --privileged --pull=newer --security-opt label=disable "${iso_build_args[@]}"
    if [[ "${UID}" -gt "0" ]]; then
        {{ SUDOIF }} chown -R "${UID}":"${GROUPS[0]}" "${PWD}"
        {{ SUDOIF }} {{ PODMAN }} rmi "${IMAGE_FULL}"
    elif [[ "${UID}" == "0" && -n "${SUDO_USER:-}" ]]; then
        {{ SUDOIF }} chown -R "${SUDO_UID}":"${SUDO_GID}" "${PWD}"
    fi

# Run ISO
[group('ISO')]
run-iso image="bluefin":
    #!/usr/bin/env bash
    set ${SET_X:+-x} -eou pipefail
    if [[ ! -f "{{ repo_image_name }}_build/output/{{ image }}.iso" ]]; then
        just build-iso {{ image }}
    fi
    port=8006;
    while grep -q "${port}" <<< "$(ss -tunalp)"; do
        port=$(( port + 1 ))
    done
    echo "Using Port: ${port}"
    echo "Connect to http://localhost:${port}"
    (sleep 30 && xdg-open http://localhost:"${port}")&
    run_args=()
    run_args+=(--rm --privileged)
    run_args+=(--pull=newer)
    run_args+=(--publish "127.0.0.1:${port}:8006")
    run_args+=(--env "CPU_CORES=4")
    run_args+=(--env "RAM_SIZE=8G")
    run_args+=(--env "DISK_SIZE=64G")
    run_args+=(--env "BOOT_MODE=windows_secure")
    run_args+=(--env "TPM=Y")
    run_args+=(--env "GPU=Y")
    run_args+=(--device=/dev/kvm)
    run_args+=(--volume "${PWD}/{{ repo_image_name }}_build/output/{{ image }}.iso":"/boot.iso":z)
    run_args+=(docker.io/qemux/qemu-docker)
    {{ PODMAN }} run "${run_args[@]}"

# Test Changelogs
[group('Changelogs')]
changelogs branch="stable" urlmd="" handwritten="":
    #!/usr/bin/env bash
    set ${SET_X:+-x} -eou pipefail
    python3 changelogs.py {{ branch }} ./output-{{ branch }}.env ./changelog-{{ branch }}.md --workdir . --handwritten "{{ handwritten }}" --urlmd "{{ urlmd }}"

# Verify Container with Cosign
[group('Utility')]
verify-container container="" registry="ghcr.io/ublue-os" key="":
    #!/usr/bin/env bash
    set ${SET_X:+-x} -eou pipefail
    if ! command -v cosign >/dev/null; then
        echo "ERROR: cosign is required to verify container signatures." >&2
        echo "Install cosign and rerun this recipe." >&2
        exit 1
    fi

    # Public Key for Container Verification
    key={{ key }}
    # Universal Blue's key, pinned here. The repo's own key is cosign.pub.
    ublue_key={{ quote(justfile_dir() / "ublue-os.pub") }}
    if [[ -z "${key:-}" && "{{ registry }}" == "ghcr.io/ublue-os" ]]; then
        key="${ublue_key}"
    fi

    {{ retry_function }}

    # Verify Container using cosign public key. --new-bundle-format=false is
    # required with cosign v3+ since containers/image, bootc, and rpm-ostree
    # do not yet support the new Sigstore bundle format.
    if ! retry cosign verify --new-bundle-format=false --key "${key}" "{{ registry }}"/"{{ container }}" >/dev/null; then
        echo "NOTICE: Verification failed. Please ensure your public key is correct."
        if [[ "${key}" == "${ublue_key}" ]]; then
            echo "If Universal Blue changed its signing key, compare ${key}"
            echo "with https://raw.githubusercontent.com/ublue-os/main/main/cosign.pub and update it."
        fi
        exit 1
    fi

# Secureboot Check
[group('Utility')]
secureboot image="bluefin":
    #!/usr/bin/env bash
    set ${SET_X:+-x}
    # Get the vmlinuz to check
    full_kernel=$({{ PODMAN }} run --rm "{{ repo_image_name }}":"{{ image }}" rpm -q kernel | grep ^kernel)
    if [ -n "$full_kernel" ]; then
        kernel_release=$(echo "$full_kernel" | sed 's/kernel-//')
    else
        full_kernel=$({{ PODMAN }} run "{{ repo_image_name }}":"{{ image }}" rpm -q kernel-longterm | grep ^kernel)
        kernel_release=$(echo "$full_kernel" | sed 's/kernel-longterm-//')
    fi
    set -eou pipefail
    TMP=$({{ PODMAN }} create "{{ repo_image_name }}":"{{ image }}" bash)
    {{ PODMAN }} cp "$TMP":/usr/lib/modules/"${kernel_release}"/vmlinuz /tmp/vmlinuz
    {{ PODMAN }} rm "$TMP"

    # Get the Public Certificates
    curl --retry 3 -Lo /tmp/kernel-sign.der https://github.com/ublue-os/kernel-cache/raw/main/certs/public_key.der
    curl --retry 3 -Lo /tmp/akmods.der https://github.com/ublue-os/kernel-cache/raw/main/certs/public_key_2.der
    openssl x509 -in /tmp/kernel-sign.der -out /tmp/kernel-sign.crt
    openssl x509 -in /tmp/akmods.der -out /tmp/akmods.crt

    # Make sure we have sbverify
    temp_name="sbverify-${RANDOM}"
    {{ PODMAN }} run -dt \
        --entrypoint /bin/sh \
        --volume /tmp/vmlinuz:/tmp/vmlinuz:z \
        --volume /tmp/kernel-sign.crt:/tmp/kernel-sign.crt:z \
        --volume /tmp/akmods.crt:/tmp/akmods.crt:z \
        --name ${temp_name} \
        alpine:edge
    {{ PODMAN }} exec "${temp_name}" apk add sbsigntool
    CMD="{{ PODMAN }} exec ${temp_name} /usr/bin/sbverify"

    # Confirm that Signatures Are Good
    $CMD --list /tmp/vmlinuz
    returncode=0
    if ! $CMD --cert /tmp/kernel-sign.crt /tmp/vmlinuz || ! $CMD --cert /tmp/akmods.crt /tmp/vmlinuz; then
        echo "Secureboot Signature Failed...."
        returncode=1
    fi
    if [[ -n "${temp_name:-}" ]]; then
        {{ PODMAN }} kill "${temp_name}"
        {{ PODMAN }} rm -f "${temp_name}"
    fi
    exit "$returncode"

# Merge Changelogs
merge-changelog:
    #!/usr/bin/env bash
    set ${SET_X:+-x} -eou pipefail
    rm -f changelog.md
    cat changelog-stable.md changelog-bazzite.md > changelog.md
    last_tag=$(git tag --list {{ repo_image_name }}-\* | sort -V | tail -1)
    date_extract="$(echo ${last_tag:-} | grep -oP '{{ repo_image_name }}-\K[0-9]+')"
    date_version="$(echo ${last_tag:-} | grep -oP '\.\K[0-9]+$' || true)"
    if [[ "${date_extract:-}" == "$(date +%Y%m%d)" ]]; then
        tag="{{ repo_image_name }}-${date_extract:-}.$(( ${date_version:-} + 1 ))"
    else
        tag="{{ repo_image_name }}-$(date +%Y%m%d)"
    fi
    cat << EOF
    {
        "title": "$tag (#$(git rev-parse --short HEAD))",
        "tag": "$tag"
    }
    EOF

lint:
    # shell
    # Note: -exec ... + (not ';') so a shellcheck failure fails this recipe.
    /usr/bin/find . -iname "*.sh" -type f -exec shellcheck "{}" +
    # yaml
    yamllint -s {{ justfile_dir() }}
    # just
    just check
    # just recipes
    just lint-recipes

format:
    # shell
    /usr/bin/find . -iname "*.sh" -type f -exec shfmt --write "{}" ';'
    # yaml
    yamlfmt {{ justfile_dir() }}
    # just
    just fix

_lint-recipe linter recipe *args:
    #!/usr/bin/env bash
    set ${SET_X:+-x} -eou pipefail
    # The rendered recipe is linted from a temp file; the trap guarantees
    # cleanup without swallowing the linter's exit status.
    lintfile="$(mktemp -t lint-{{ recipe }}.XXXXXXXXXX)"
    trap 'rm -f "${lintfile}"' EXIT
    just -n {{ recipe }} {{ args }} > "${lintfile}" 2>&1
    echo "Linting {{ recipe }} with {{ linter }}"
    {{ linter }} "${lintfile}"

lint-recipes:
    #!/usr/bin/bash
    for recipe in build chunk build-iso run-iso; do
        just _lint-recipe "shellcheck -e SC2050,SC2194" "${recipe}" bluefin
    done
    just _lint-recipe "shellcheck -e SC2050,SC2194" generate-ci-matrix Bazzite false

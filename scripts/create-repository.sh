#!/usr/bin/env bash

set -Eeuo pipefail

readonly incoming_dir="${INCOMING_DIR:-/incoming}"
readonly repository_dir="${REPOSITORY_DIR:-/repository}"
readonly repository_name="${REPOSITORY_NAME:-fuego-repo}"
readonly repository_key="${REPOSITORY_KEY:-/run/secrets/repository-key.asc}"
readonly removal_file="${REMOVE_PACKAGES_FILE:-/remove-packages}"
readonly repository_server="${REPOSITORY_SERVER:-file:///absolute/path/to/private-repo/x86_64-v3}"

mkdir -p "$repository_dir"
rm -f "${repository_dir}/.gitkeep"

package_name_from_archive() {
    bsdtar -xOf "$1" .PKGINFO |
        awk -F ' = ' '$1 == "pkgname" { print $2; exit }'
}

remove_repository_package() {
    local target_name="$1"
    local package_file package_name
    local removed=0

    while IFS= read -r -d '' package_file; do
        package_name="$(package_name_from_archive "$package_file")"
        if [[ "$package_name" == "$target_name" ]]; then
            printf 'Removing %s from the repository.\n' \
                "$(basename "$package_file")"
            rm -f "$package_file" "${package_file}.sig"
            removed=1
        fi
    done < <(
        find "$repository_dir" -maxdepth 1 -type f \
            -name '*.pkg.tar.zst' \
            -print0 |
            sort -z
    )

    if (( removed == 0 )); then
        printf '%s is already absent from the repository.\n' "$target_name"
    fi
}

# GitHub 会在上传 Release 资产时改写文件名：把特殊字符替换成 "."、
# 合并连续的 "."，并去掉首尾的 "."。repo-add 会把本地文件名原样写入
# %FILENAME%，pacman 再按这个名字下载；若与上传后的资产名不一致，
# 客户端会请求到一个不存在的 URL（例如 epoch 版本 1:4.7.0 上传后
# 实际叫 1.4.7.0，返回 404）。这里预先把包文件名改成 GitHub 会保存
# 的名字，保证数据库与资产一致。
github_asset_name() {
    local name="$1"
    local result
    result="${name//[^A-Za-z0-9._-]/.}"
    while [[ "$result" == *..* ]]; do
        result="${result//../.}"
    done
    while [[ "$result" == .* ]]; do
        result="${result#.}"
    done
    while [[ "$result" == *. ]]; do
        result="${result%.}"
    done
    printf '%s' "$result"
}

# 在生成仓库数据库之前，把仓库目录中的包文件重命名为 GitHub 实际
# 保存的资产名（若存在 .sig 签名一并跟随改名），避免 %FILENAME% 与
# 上传后的资产名不一致。
sanitize_package_filenames() {
    local package_file package_name sanitized_name destination
    while IFS= read -r -d '' package_file; do
        package_name="$(basename "$package_file")"
        sanitized_name="$(github_asset_name "$package_name")"
        [[ "$sanitized_name" == "$package_name" ]] && continue

        if [[ -z "$sanitized_name" ]]; then
            printf 'Sanitized filename is empty for %s.\n' \
                "$package_name" >&2
            exit 1
        fi
        destination="${repository_dir}/${sanitized_name}"
        if [[ -e "$destination" ]]; then
            printf 'Sanitized filename collision: %s and %s.\n' \
                "$package_name" "$sanitized_name" >&2
            exit 1
        fi
        mv -f "$package_file" "$destination"
        if [[ -f "${package_file}.sig" ]]; then
            mv -f "${package_file}.sig" "${destination}.sig"
        fi
        printf 'Renamed package asset for GitHub: %s -> %s\n' \
            "$package_name" "$sanitized_name"
    done < <(
        find "$repository_dir" -maxdepth 1 -type f \
            -name '*.pkg.tar.zst' \
            -print0 |
            sort -z
    )
}

mapfile -d '' incoming_packages < <(
    # skipped-noop 里的包是验闸门判定为「同版本空转」挪出来的（例如 VCS 包
    # 重建出与已发布完全相同的版本），绝不能拷进仓库：它会覆盖同名已发布
    # 文件的字节，publish-r2 随后会以「content differs」拒绝整批上传。
    find "$incoming_dir" -type d -name skipped-noop -prune -o \
        -type f -name '*.pkg.tar.zst' -print0 | sort -z
)

removal_packages=()
if [[ -f "$removal_file" ]]; then
    mapfile -t removal_packages < <(
        sed '/^[[:space:]]*$/d' "$removal_file" | sort -u
    )
fi

if (( ${#incoming_packages[@]} == 0 && ${#removal_packages[@]} == 0 )); then
    printf 'No package files or removals were provided.\n' >&2
    exit 1
fi

for package_name in "${removal_packages[@]}"; do
    if [[ ! "$package_name" =~ ^[A-Za-z0-9@._+-]+$ ]]; then
        printf 'Invalid package name in %s: %s\n' \
            "$removal_file" "$package_name" >&2
        exit 1
    fi
    remove_repository_package "$package_name"
done

for package_file in "${incoming_packages[@]}"; do
    package_name="$(package_name_from_archive "$package_file")"
    if [[ -z "$package_name" ]]; then
        printf 'Unable to read pkgname from %s.\n' "$package_file" >&2
        exit 1
    fi

    remove_repository_package "$package_name"
    destination="${repository_dir}/$(basename "$package_file")"
    cp "$package_file" "$destination"
done

sanitize_package_filenames

mapfile -d '' repository_packages < <(
    find "$repository_dir" -maxdepth 1 -type f \
        -name '*.pkg.tar.zst' \
        -print0 |
        sort -z
)

signing_key=""
# 允许经 0600 文件传密码：放进 --env 的密码在宿主机 ps 里可见。
if [[ -n "${REPOSITORY_KEY_PASSPHRASE_FILE:-}" ]]; then
    REPOSITORY_KEY_PASSPHRASE="$(<"${REPOSITORY_KEY_PASSPHRASE_FILE}")"
fi
if [[ -s "$repository_key" ]]; then
    export GNUPGHOME=/tmp/repository-gnupg
    install -d -m0700 "$GNUPGHOME"
    gpg --batch --import "$repository_key"
    signing_key="$(
        gpg --batch --with-colons --list-secret-keys |
            awk -F: '$1 == "fpr" { print $10; exit }'
    )"

    if [[ -z "$signing_key" ]]; then
        printf 'No secret signing key was found in %s.\n' "$repository_key" >&2
        exit 1
    fi

    for package_file in "${repository_packages[@]}"; do
        rm -f "${package_file}.sig"
        gpg --batch --yes --pinentry-mode loopback \
            --passphrase "${REPOSITORY_KEY_PASSPHRASE:-}" \
            --local-user "$signing_key" \
            --detach-sign "$package_file"
    done

    gpg --batch --armor --export "$signing_key" \
        > "${repository_dir}/${repository_name}-key.asc"
else
    rm -f "${repository_dir}"/*.pkg.tar.zst.sig
    rm -f "${repository_dir}/${repository_name}-key.asc"
fi

database="${repository_dir}/${repository_name}.db.tar.zst"
rm -f \
    "${repository_dir}/${repository_name}.db" \
    "${repository_dir}/${repository_name}.db.tar.zst" \
    "${repository_dir}/${repository_name}.db.tar.zst.old" \
    "${repository_dir}/${repository_name}.db.sig" \
    "${repository_dir}/${repository_name}.db.tar.zst.sig" \
    "${repository_dir}/${repository_name}.files" \
    "${repository_dir}/${repository_name}.files.tar.zst" \
    "${repository_dir}/${repository_name}.files.tar.zst.old" \
    "${repository_dir}/${repository_name}.files.sig" \
    "${repository_dir}/${repository_name}.files.tar.zst.sig"

if (( ${#repository_packages[@]} > 0 )); then
    repo-add --include-sigs "$database" "${repository_packages[@]}"

    # repo-add --include-sigs embeds each package's signature in the database's
    # %PGPSIG% field but leaves no detached <pkg>.pkg.tar.zst.sig on disk.
    # pacman, when it finds %PGPSIG% for a package and is asked to verify it,
    # still fetches <pkg>.pkg.tar.zst.sig next to the package; a 404 there is
    # read as a file and rejects the whole transaction with "Exceeded the
    # maximum allowed file size (16384)" even though the package is valid.
    # Materialize the embedded signature back into a real detached .sig so the
    # package is installable without rebuilding anything.
    if [[ -n "$signing_key" ]]; then
        # Each desc record is "%KEY%\n<value>\n\n": the key sits on its own
        # line and the value on the next, so the parser reads the key line then
        # the following line -- there is no " = " separator here.
        while IFS= read -r member; do
            filename="$(bsdtar -xOf "$database" --include "$member" 2>/dev/null |
                awk '$0 == "%FILENAME%" { getline; print; exit }')"
            [[ -n "$filename" ]] || continue
            bsdtar -xOf "$database" --include "$member" 2>/dev/null |
                awk '$0 == "%PGPSIG%" { getline; print; exit }' |
                base64 -d > "${repository_dir}/${filename}.sig" 2>/dev/null ||
                printf 'warning: could not materialize the %%PGPSIG%% signature for %s\n' \
                    "$filename" >&2
        done < <(bsdtar -tf "$database" 2>/dev/null | grep '/desc$' || true)
    fi
else
    for archive in \
        "${repository_dir}/${repository_name}.db.tar.zst" \
        "${repository_dir}/${repository_name}.files.tar.zst"; do
        bsdtar --create --file - --format ustar --files-from /dev/null |
            zstd --quiet --stdout > "$archive"
    done
    ln -sfn \
        "${repository_name}.db.tar.zst" \
        "${repository_dir}/${repository_name}.db"
    ln -sfn \
        "${repository_name}.files.tar.zst" \
        "${repository_dir}/${repository_name}.files"
fi

if [[ -n "$signing_key" ]]; then
    for archive in \
        "${repository_dir}/${repository_name}.db.tar.zst" \
        "${repository_dir}/${repository_name}.files.tar.zst"; do
        gpg --batch --yes --pinentry-mode loopback \
            --passphrase "${REPOSITORY_KEY_PASSPHRASE:-}" \
            --local-user "$signing_key" \
            --detach-sign "$archive"
    done

    ln -sfn \
        "${repository_name}.db.tar.zst.sig" \
        "${repository_dir}/${repository_name}.db.sig"
    ln -sfn \
        "${repository_name}.files.tar.zst.sig" \
        "${repository_dir}/${repository_name}.files.sig"

    # Signatures are still produced and published (<repo>.db.sig etc.), but the
    # .conf does not force pacman to require them. 'Required DatabaseRequired'
    # makes first contact impossible without a manual 'pacman-key --lsign-key':
    # the database cannot be validated until the key is trusted, the keyring
    # package cannot be installed until the database syncs, and the key cannot
    # be fetched from a keyserver it was never uploaded to. The default
    # 'Optional TrustedOnly' verifies whatever signature is present and only
    # refuses a key the local keyring explicitly distrusts, so a fresh machine
    # can sync, install fuego-repo-keyring, and then be fully verified.
    signature_level="Optional TrustedOnly"
else
    signature_level="Never"
fi

# pacman 直接下载 <repo>.db / <repo>.files，而 GitHub Release 资产不支持
# 符号链接，因此把仓库发布为不带 .tar.zst 后缀的常规文件。
rm -f \
    "${repository_dir}/${repository_name}.db" \
    "${repository_dir}/${repository_name}.files" \
    "${repository_dir}/${repository_name}.db.sig" \
    "${repository_dir}/${repository_name}.files.sig"
mv -f \
    "${repository_dir}/${repository_name}.db.tar.zst" \
    "${repository_dir}/${repository_name}.db"
mv -f \
    "${repository_dir}/${repository_name}.files.tar.zst" \
    "${repository_dir}/${repository_name}.files"
if [[ -n "$signing_key" ]]; then
    mv -f \
        "${repository_dir}/${repository_name}.db.tar.zst.sig" \
        "${repository_dir}/${repository_name}.db.sig"
    mv -f \
        "${repository_dir}/${repository_name}.files.tar.zst.sig" \
        "${repository_dir}/${repository_name}.files.sig"
fi
rm -f \
    "${repository_dir}/${repository_name}.db.tar.zst.old" \
    "${repository_dir}/${repository_name}.files.tar.zst.old"

cat > "${repository_dir}/${repository_name}.conf" <<EOF
[${repository_name}]
SigLevel = ${signature_level}
Server = ${repository_server}
EOF

(
    cd "$repository_dir"
    if (( ${#repository_packages[@]} > 0 )); then
        sha256sum ./*.pkg.tar.zst > SHA256SUMS
    else
        : > SHA256SUMS
    fi
)

printf 'Repository %s now contains:\n' "$repository_name"
ls -lh "$repository_dir"

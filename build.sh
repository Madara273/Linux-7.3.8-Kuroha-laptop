#!/usr/bin/env bash
# Build and package the Kuroha desktop kernel for Garuda Linux.
set -euo pipefail

pink='' cyan='' purple='' green='' red='' reset=''
if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
    pink=$'\e[38;5;206m'
    cyan=$'\e[36m'
    purple=$'\e[1;35m'
    green=$'\e[92m'
    red=$'\e[31m'
    reset=$'\e[0m'
fi

usage() {
    cat <<'EOF'
Використання: ./build.sh [--install | --install-only]

  Без параметрів  Зібрати ядро й пакети pacman.
  --install      Зібрати й встановити обидва пакети.
  --install-only Встановити наявні пакети.

KUROHA_JOBS      Кількість паралельних завдань, типово до 8.
KUROHA_PKGDIR    Тека пакетів, типово packages поруч із репозиторієм.
KUROHA_BUILD_DIR Тека збірки, типово кеш із назвою коміту.
EOF
}

fail() {
    printf '%s[ПОМИЛКА]%s %s\n' "$red" "$reset" "$*" >&2
    exit 1
}

step() {
    printf '\n%s━━━ %s ━━━%s\n' "$purple" "$1" "$reset"
}

write_recipe() {
    cat > "$build_dir/packaging/PKGBUILD" <<'EOF'
# Reuse the kernel's pacman staging functions with Kuroha package metadata.
source "${KUROHA_BUILD_TREE}/scripts/package/PKGBUILD"
pkgver=$KUROHA_VERSION
pkgrel=$KUROHA_PKGREL
pkgdesc='Kuroha Linux kernel with LRNG'
url='https://github.com/Madara273/Linux-7.3.8-Kuroha-laptop'

_prologue() {
    export MAKEFLAGS="$KBUILD_MAKEFLAGS"
    cd "$KUROHA_BUILD_TREE"
}

package_linux-kuroha() {
    depends=(coreutils kmod initramfs)
    _package
}

package_linux-kuroha-headers() {
    depends=("linux-kuroha=${pkgver}-${pkgrel}" clang llvm lld pahole)
    _package-headers

    local builddir="$pkgdir/usr/lib/modules/$KERNELRELEASE/build"
    install -m644 localversion.10-pkgrel localversion.20-pkgname "$builddir/"
    if grep -qx CONFIG_DEBUG_INFO_BTF_MODULES=y include/config/auto.conf; then
        llvm-objcopy --strip-debug vmlinux "$builddir/vmlinux"
    fi
    if grep -qx CONFIG_RUST=y include/config/auto.conf; then
        install -Dt "$builddir/rust" -m644 rust/*.rmeta
        install -Dt "$builddir/rust" rust/*.so
        find rust -type f -name 'generated_*.rs' -exec install -Dm644 {} "$builddir/{}" \;
    fi
}
EOF
}

check_packages() {
    local directory=$1
    [[ $(pacman -Qp -- "$directory/$kernel_package") == "linux-kuroha $package_version" ]] ||
        fail "Не вдалося перевірити пакет ядра в $directory."
    [[ $(pacman -Qp -- "$directory/$headers_package") == "linux-kuroha-headers $package_version" ]] ||
        fail "Не вдалося перевірити пакет заголовків у $directory."
    [[ $(bsdtar -xOf "$directory/$kernel_package" "usr/lib/modules/$release/pkgbase") == linux-kuroha ]] ||
        fail 'Пакет ядра має невідповідний pkgbase або реліз.'
    [[ $(bsdtar -xOf "$directory/$headers_package" "usr/lib/modules/$release/build/include/config/kernel.release") == "$release" ]] ||
        fail 'Пакет заголовків має невідповідний реліз.'

    local kernel_date headers_date
    kernel_date=$(bsdtar -xOf "$directory/$kernel_package" .BUILDINFO | awk '/^builddate = / {print $3}')
    headers_date=$(bsdtar -xOf "$directory/$headers_package" .BUILDINFO | awk '/^builddate = / {print $3}')
    [[ -n $kernel_date && $kernel_date == "$headers_date" ]] ||
        fail 'Ядро й заголовки мають бути з однієї збірки.'
}

case "${1:-}" in
    '') mode=build ;;
    --install) mode=build-and-install ;;
    --install-only) mode=install ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; fail "Невідомий параметр $1." ;;
esac
[[ $# -le 1 ]] || fail 'Передай щонайбільше один параметр.'
(( EUID != 0 )) || fail 'Запусти скрипт від звичайного користувача.'

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source_commit=$(git -C "$repo_dir" rev-parse HEAD)
kernel_version=$(make -s --no-print-directory -C "$repo_dir" kernelversion)
pkgrel=$(git -C "$repo_dir" show "$source_commit:localversion.10-pkgrel")
pkgrel=${pkgrel#-}
[[ $pkgrel =~ ^[0-9]+$ ]] || fail "Некоректний номер пакування $pkgrel."
package_version="$kernel_version-$pkgrel"
release="$package_version-Kuroha"
pkgdir=${KUROHA_PKGDIR:-"$repo_dir/../packages"}
kernel_package="linux-kuroha-$package_version-x86_64.pkg.tar.zst"
headers_package="linux-kuroha-headers-$package_version-x86_64.pkg.tar.zst"
mkdir -p -- "$pkgdir"
pkgdir=$(cd -- "$pkgdir" && pwd -P)
exec 9>"$pkgdir/.kuroha.lock"
flock -n 9 || fail "Уже виконується збірка або встановлення в $pkgdir."

printf '%s━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%s\n' "$pink" "$reset"
printf '%s           K U R O H A   K E R N E L%s\n' "$purple" "$reset"
printf '%s             Linux %s%s\n' "$cyan" "$release" "$reset"
printf '%s━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%s\n' "$pink" "$reset"

if [[ $mode != install ]]; then
    for tool in clang ld.lld llvm-objcopy rustc bindgen pahole makepkg fakeroot; do
        command -v "$tool" >/dev/null || fail "Потрібна програма $tool."
    done
    cores=$(nproc)
    default_jobs=$((cores < 8 ? cores : 8))
    jobs=${KUROHA_JOBS:-$default_jobs}
    [[ $jobs =~ ^[1-9][0-9]*$ ]] || fail 'KUROHA_JOBS має бути додатним числом.'

    build_dir=${KUROHA_BUILD_DIR:-"${XDG_CACHE_HOME:-$HOME/.cache}/kuroha/$source_commit"}
    mkdir -p -- "$build_dir/tree" "$build_dir/packaging" "$build_dir/packages"
    build_dir=$(cd -- "$build_dir" && pwd -P)
    exec 8>"$build_dir/.kuroha.lock"
    flock -n 8 || fail "Тека збірки вже використовується: $build_dir"
    tree="$build_dir/tree"
    log="$build_dir/build.sh.log"
    : > "$log"

    if [[ -f $build_dir/source-commit ]]; then
        [[ $(< "$build_dir/source-commit") == "$source_commit" ]] ||
            fail "Тека збірки належить іншому коміту: $build_dir"
    else
        step 'Вихідний код'
        git -C "$repo_dir" archive "$source_commit" | tar -xf - -C "$tree"
        printf '%s\n' "$source_commit" > "$build_dir/source-commit"
    fi
    step "Компіляція · Clang · $jobs завдань"
    printf '%sКоміт:%s %s\n' "$cyan" "$reset" "$source_commit"
    printf '%sЖурнал:%s %s\n' "$cyan" "$reset" "$log"
    kbuild_args=(LLVM=1 LD=ld.lld LOCALVERSION=)
    make -C "$tree" "${kbuild_args[@]}" olddefconfig 2>&1 | tee -a "$log"
    actual_release=$(make -s --no-print-directory -C "$tree" "${kbuild_args[@]}" kernelrelease)
    [[ $actual_release == "$release" ]] || fail "Очікував $release, отримав $actual_release."
    make -C "$tree" "${kbuild_args[@]}" -j"$jobs" bzImage modules 2>&1 | tee -a "$log"

    step 'Пакети pacman'
    write_recipe
    (
        cd "$build_dir/packaging"
        env KUROHA_BUILD_TREE="$tree" KUROHA_VERSION="$kernel_version" KUROHA_PKGREL="$pkgrel" \
            PACMAN_PKGBASE=linux-kuroha PACMAN_EXTRAPACKAGES=headers KBUILD_REVISION="$pkgrel" \
            PKGDEST="$build_dir/packages" KERNELRELEASE="$release" \
            MAKE=make LLVM=1 LD=ld.lld LOCALVERSION= CC=clang HOSTCC=clang SRCARCH=x86 srctree="$tree" \
            KBUILD_MAKEFLAGS="-j$jobs ${kbuild_args[*]}" \
            makepkg --repackage --force
    ) 2>&1 | tee -a "$log"
    check_packages "$build_dir/packages"
    install -m644 "$build_dir/packages/$kernel_package" "$build_dir/packages/$headers_package" "$pkgdir/"
fi

check_packages "$pkgdir"
printf '%s[ГОТОВО]%s %s\n' "$green" "$reset" "$pkgdir/$kernel_package" "$green" "$reset" "$pkgdir/$headers_package"
if [[ $mode != build ]]; then
    step 'Встановлення'
    sudo pacman -U -- "$pkgdir/$kernel_package" "$pkgdir/$headers_package"
    [[ -s /boot/vmlinuz-linux-kuroha && -s /boot/initramfs-linux-kuroha.img ]] ||
        fail 'Dracut не створив очікувані файли Kuroha в /boot.'
    if pacman -Q nvidia-open-dkms >/dev/null 2>&1; then
        modinfo -k "$release" nvidia >/dev/null ||
            fail "DKMS не підготував модуль NVIDIA для $release."
    fi
    printf '%s[ГОТОВО]%s Перезавантаж ноутбук і вибери Kuroha в GRUB.\n' "$green" "$reset"
fi

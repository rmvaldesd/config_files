#!/usr/bin/env bash

# Salir inmediatamente si un comando falla para evitar instalaciones parciales rotas
set -e

# makepkg (usado para compilar yay) se niega a correr como root; ejecuta este script como tu usuario normal
if [ "$EUID" -eq 0 ]; then
    echo "ERROR: No ejecutes este script como root/sudo. El script pedirá sudo solo cuando lo necesite."
    exit 1
fi

echo "=== Iniciando instalación del entorno Hyprland ==="

# --- Prechequeos: fallar a los segundos y con mensaje claro, no a los 10 minutos ---
# Van ANTES del bloque de sudo para no pedirte la contraseña sólo para dar un error.

# Requiere un sistema BOOTEADO: la sección 7 usa systemctl con --now, timedatectl y
# udevadm, que necesitan systemd corriendo como init. El check es el sd_booted() de
# systemd (/run/systemd/system existe sólo bajo systemd como PID 1). El caso
# arch-chroot igual lo bloquea el check de root de arriba: dentro de un chroot sos root.
if [ ! -d /run/systemd/system ]; then
    echo "ERROR: no hay systemd corriendo (¿chroot o contenedor?). Bootea la instalación"
    echo "       y ejecuta este script desde una TTY con tu usuario normal."
    exit 1
fi

# pacman con --noconfirm responde que NO a los prompts de eliminación de conflictos:
# si el equipo trae la pila de audio vieja (típico de un archinstall con perfil de
# audio), la sección 3 moriría con "unresolvable package conflicts" al instalar
# PipeWire, con el 80% del script sin correr. Mejor avisar acá con el comando exacto.
conflictivos=()
for paquete in pulseaudio pulseaudio-alsa pulseaudio-bluetooth jack2 pipewire-media-session; do
    pacman -Qq "$paquete" &>/dev/null && conflictivos+=("$paquete")
done
if [ "${#conflictivos[@]}" -gt 0 ]; then
    echo "ERROR: hay paquetes instalados que entran en conflicto con PipeWire/WirePlumber:"
    printf '         %s\n' "${conflictivos[@]}"
    echo "       Eliminálos y volvé a correr el script:"
    echo "         sudo pacman -Rns ${conflictivos[*]}"
    exit 1
fi

# --- iGPU driver: the one question this script asks ---------------------------------
# Recent Intel iGPUs are claimed by two kernel drivers, xe (newer) and i915 (older), and
# which one behaves better depends on the exact model, so it cannot be decided here once
# for every machine. It is asked NOW, with the prechecks, so the rest of the run stays
# unattended; section 15 applies the answer with scripts/apply-igpu-driver.sh.
#
# The question only appears when it is a real choice: an Intel GPU that BOTH modules
# list. On anything else (AMD, an older Intel that only i915 supports) nothing is asked
# and nothing is pinned. Blocking i915 on a GPU xe cannot drive would leave the machine
# without graphics.
#
# Default answer: xe, the newer one. The exception is a machine that already has a driver
# pinned from an earlier run: there the default is to keep it, so rerunning the installer
# and pressing Enter never flips a driver that was chosen on purpose.
#
# To skip the question (a scripted run): IGPU_DRIVER=xe|i915|default bash archdesktopinstall.sh
# With no terminal to ask on, the default is used.
#
# The detection is repeated here instead of calling the script because on a fresh machine
# the repo is not cloned yet (that is section 8). modules.alias is read from disk rather
# than through modinfo: after a kernel upgrade without a reboot the running kernel's
# module directory is gone and modinfo finds nothing.
igpu_driver=""     # xe | i915 | default; empty = no choice on this hardware, leave it alone
igpu_id=""
igpu_en_uso=""
for dispositivo in /sys/bus/pci/devices/*; do
    [ "$(cat "$dispositivo/vendor" 2>/dev/null)" = "0x8086" ] || continue
    case "$(cat "$dispositivo/class" 2>/dev/null)" in
        0x03*)
            igpu_id="$(cut -c3- "$dispositivo/device")"
            igpu_en_uso="$(basename "$(readlink "$dispositivo/driver" 2>/dev/null)")"
            break
            ;;
    esac
done
if [ -n "$igpu_id" ]; then
    igpu_soportan="$(grep -hi "^alias pci:v00008086d0000${igpu_id}sv" /usr/lib/modules/*/modules.alias 2>/dev/null \
        | awk '{print $NF}' | sort -u | tr '\n' ' ')"
    if [[ " $igpu_soportan " == *" xe "* && " $igpu_soportan " == *" i915 "* ]]; then
        igpu_fijado=""
        case "$(grep -s -- '^[^#]' /etc/cmdline.d/xe-graphics.conf || true)" in
            *"xe.force_probe=!$igpu_id"*)   igpu_fijado="i915" ;;
            *"i915.force_probe=!$igpu_id"*) igpu_fijado="xe" ;;
        esac
        igpu_default="${igpu_fijado:-xe}"

        if [ -n "${IGPU_DRIVER:-}" ]; then
            case "$IGPU_DRIVER" in
                xe|i915|default) igpu_driver="$IGPU_DRIVER" ;;
                *)
                    echo "ERROR: IGPU_DRIVER='$IGPU_DRIVER' is not valid. Use xe, i915 or default."
                    exit 1
                    ;;
            esac
        elif [ -t 0 ]; then
            echo
            echo "The Intel GPU (8086:$igpu_id) can run on two kernel drivers."
            echo "In use now: ${igpu_en_uso:-none}.  Pinned: ${igpu_fijado:-nothing}."
            echo "  xe       the newer driver"
            echo "  i915     the older driver"
            echo "  default  pin neither; the kernel decides"
            while true; do
                read -r -p "Driver [$igpu_default]: " igpu_driver
                igpu_driver="${igpu_driver:-$igpu_default}"
                case "$igpu_driver" in
                    xe|i915|default) break ;;
                    *) echo "Type xe, i915 or default." ;;
                esac
            done
        else
            igpu_driver="$igpu_default"
        fi
        echo "-> iGPU driver: $igpu_driver (applied in section 15)."
    fi
fi

# El script está pensado para correr desatendido: pide la contraseña UNA vez acá y
# después no vuelve a interrumpir.
#
# Son dos mecanismos distintos y hacen falta los dos:
#   1. Este bloque, para la contraseña: 'sudo -v' la pide una vez y el bucle en
#      segundo plano refresca el timestamp cada 60s. Sin él, las descargas largas
#      superan el timeout de 5 minutos y sudo volvería a preguntar a mitad de proceso.
#      El trap mata el keepalive al salir, pase lo que pase.
#   2. El '--noconfirm' de cada pacman/yay/makepkg, para los prompts de los propios
#      instaladores ("Proceed with installation? [Y/n]"), que no tienen nada que ver
#      con sudo.
#
# Ojo con --noconfirm: toma la respuesta POR DEFECTO en todo, incluida la elección de
# proveedor cuando una dependencia tiene varios candidatos. En una instalación limpia
# con estos paquetes el default es el correcto, pero si algún día agregás algo con
# proveedores en conflicto, revisá esa parte a mano.
sudo -v
( while true; do sudo -n true; sleep 60; done ) 2>/dev/null &
SUDO_KEEPALIVE_PID=$!
trap 'kill "$SUDO_KEEPALIVE_PID" 2>/dev/null' EXIT

# ==========================================
# 0. LLAVERO DE FIRMAS (KEYRING)
# ==========================================
# Si se instala desde una ISO con meses de antigüedad, las llaves de firma quedan obsoletas y
# pacman falla con errores de "invalid or corrupted package"; actualizar el llavero primero lo evita.
echo "-> Actualizando el llavero de firmas de Arch..."
sudo pacman -Sy --noconfirm archlinux-keyring

# ==========================================
# 1. ACTUALIZACIÓN Y HERRAMIENTAS BASE
# ==========================================
echo "-> Actualizando sistema e instalando herramientas base..."
paquetes_base=(
    base-devel        # Grupo de herramientas de compilación (gcc, make, etc.); requerido para construir paquetes AUR.
    git               # Sistema de control de versiones; necesario para clonar yay y tus dotfiles.
    wget              # Descarga de archivos por línea de comandos.
    curl              # Transferencia de datos por URL; requerido por muchos scripts e instaladores.
)
sudo pacman -Syu --needed --noconfirm "${paquetes_base[@]}"

# ==========================================
# 2. INSTALACIÓN DE YAY (AUR HELPER)
# ==========================================
if ! command -v yay &> /dev/null; then
    echo "-> Instalando yay (AUR helper)..."
    rm -rf /tmp/yay   # Limpia restos de una ejecución anterior fallida para que el clone no falle
    git clone https://aur.archlinux.org/yay.git /tmp/yay
    cd /tmp/yay
    makepkg -si --noconfirm
    cd - > /dev/null
    echo "-> yay se ha instalado correctamente."
else
    echo "-> yay ya está instalado en el sistema."
fi

# ==========================================
# 3. SOPORTE DE GRÁFICOS, AUDIO Y SISTEMA
# ==========================================
echo "-> Instalando controladores de video, audio y soporte XWayland..."
paquetes_sistema=(
    xorg-xwayland      # Capa de compatibilidad para ejecutar aplicaciones nativas de X11 dentro de Wayland.
    pipewire           # Servidor moderno de bajo nivel para gestionar audio y video.
    pipewire-alsa      # Capa de compatibilidad para aplicaciones que usan el sistema ALSA antiguo.
    pipewire-pulse     # Reemplazo de PulseAudio; permite que las apps que buscan PulseAudio funcionen con PipeWire.
    pipewire-jack      # Soporte para audio profesional/baja latencia (JACK) a través de PipeWire.
    wireplumber        # El gestor de sesiones para PipeWire; decide cómo se enrutan las entradas y salidas de audio.
    sof-firmware       # Firmware Sound Open Firmware; imprescindible para el audio de los portátiles Intel modernos.
    alsa-firmware      # Firmware adicional para tarjetas de sonido antiguas o específicas que lo requieren.
    alsa-ucm-conf      # Perfiles de configuración (Use Case Manager) que definen el enrutado correcto de altavoces y micrófonos.
    alsa-utils         # Herramientas de línea de comandos de ALSA (alsamixer, aplay, speaker-test) para diagnosticar el audio.
    linux-firmware     # Blobs de firmware para el kernel (Wi-Fi, gráficos, bluetooth y otros dispositivos).
    mesa               # Controladores de código abierto para aceleración gráfica 3D (Intel/AMD).
    intel-media-driver # Driver VA-API para GPUs Intel modernas (Broadwell en adelante); habilita la aceleración por hardware de video (decodificación/codificación) para mpv, Firefox, etc.
    libva-utils        # Herramientas de diagnóstico de VA-API (vainfo) para verificar que la aceleración de video por hardware esté activa.
    pciutils           # Trae 'lspci'. Imprescindible para saber QUÉ driver reclamó realmente la iGPU: 'lspci -nnk -s 00:02.0' muestra el "Kernel driver in use" (i915 vs xe). En Meteor Lake ambos módulos reclaman el device y no se puede asumir cuál ganó.
    intel-gpu-tools    # Trae 'intel_gpu_top' y utilidades de diagnóstico de la iGPU. Es la herramienta para ver ocupación de los engines (render/blitter/video) y correlacionar pegones del escritorio con carga real de GPU.
    fwupd              # Actualizador de firmware desde Linux ('fwupdmgr get-updates' / 'update'). En este ThinkPad importa de verdad: varios bugs de la iGPU Meteor Lake (los 'TLB invalidation fence timeout' del driver xe que congelan la pantalla ~1s) se mitigan con PCODE nuevo que llega por BIOS, y esto evita tener que bootear a Windows para actualizarlo.
    networkmanager     # Demonio encargado de gestionar las conexiones a internet (Ethernet y Wi-Fi).
    bluez              # Pila oficial del protocolo Bluetooth en Linux.
    bluez-utils        # Herramientas de línea de comandos para emparejar y gestionar dispositivos Bluetooth.
)
sudo pacman -S --needed --noconfirm "${paquetes_sistema[@]}"

# ==========================================
# 4. NÚCLEO DEL ENTORNO DE ESCRITORIO
# ==========================================
echo "-> Instalando Hyprland, Ghostty, Waybar y herramientas principales..."
paquetes_escritorio=(
    hyprland                      # El compositor/gestor de ventanas principal basado en Wayland.
    waybar                        # La barra de estado superior/inferior altamente configurable mediante CSS.
    ghostty                       # Terminal moderna y ultrarrápida que utiliza aceleración por GPU.
    foot                          # Terminal Wayland nativo, minimalista y de bajo consumo de recursos.
    rofi                          # Lanzador de aplicaciones y menús dinámicos (con soporte nativo para Wayland).
    firefox                       # Navegador web principal.
    chromium                      # Navegador secundario; Waybar lo usa para abrir Google Calendar en modo app (on-click del reloj).
    hyprlock                      # Aplicación oficial de Hyprland para bloquear la pantalla de forma estética.
    hypridle                      # Demonio que gestiona la inactividad del sistema (apagar pantalla, suspender, activar hyprlock).
    xdg-desktop-portal-hyprland   # Permite compartir pantalla (en Meet/Discord) y comunicar apps con el compositor.
    xdg-desktop-portal-gtk        # Complementa al portal de Hyprland: provee el diálogo de abrir/guardar archivos que ese no implementa.
    qt6-wayland                   # Añade soporte nativo de Wayland para aplicaciones desarrolladas en Qt6.
    qt5-wayland                   # Añade soporte nativo de Wayland para aplicaciones desarrolladas en Qt5.
    ly                            # Display manager minimalista en TUI; pantalla de login que lanza la sesión de Hyprland.
)
sudo pacman -S --needed --noconfirm "${paquetes_escritorio[@]}"

# ==========================================
# 5. UTILIDADES DEL ECOSISTEMA Y PREFERENCIAS
# ==========================================
echo "-> Instalando utilidades complementarias..."
paquetes_utilidades=(
    hyprpaper         # Gestor oficial de fondos de pantalla para Hyprland (ligero y soporta múltiples monitores).
    mako              # Servidor de notificaciones minimalista y ligero diseñado para Wayland.
    grim              # Herramienta para tomar capturas de pantalla en Wayland.
    slurp             # Permite seleccionar una región de la pantalla con el ratón (se usa en combinación con grim).
    wl-clipboard      # Utilidad para gestionar el portapapeles (copiar/pegar) desde la terminal en Wayland.
    wtype             # Inyecta texto en Wayland simulando tecleo. Es el backend de escritura del dictado por voz (voxtype): sin él voxtype no puede tipear la transcripción sobre la app activa.
    polkit-gnome      # Agente de autenticación gráfica; levanta la ventana flotante para pedir tu clave sudo.
    thunar            # Gestor de archivos gráfico y ligero del entorno XFCE.
    tumbler           # Extensión para Thunar que permite generar miniaturas (thumbnails) de imágenes y videos.
    # --- Archivos comprimidos desde el menú contextual de Thunar ---
    # Son TRES capas y hacen falta las tres: el plugin pone las opciones en el menú, el
    # archivador las ejecuta, y los descompresores de línea de comandos son los que
    # realmente abren cada formato. Falta cualquiera de las tres y no pasa nada:
    # sin el plugin no aparece la opción, y sin el binario del formato la opción aparece
    # pero falla al usarla (xarchiver no avisa qué le falta, sólo no extrae).
    thunar-archive-plugin # Agrega "Extraer aquí", "Extraer en..." y "Comprimir..." al menú del clic derecho. NO descomprime nada por su cuenta: sólo llama al archivador que encuentre instalado (xarchiver, file-roller, ark, engrampa). Al instalarlo hay que reiniciar Thunar ('thunar -q') para que cargue el plugin; en un equipo nuevo no hace falta porque todavía no está corriendo.
    xarchiver         # El archivador que usa el plugin. Se elige sobre file-roller porque es GTK puro y no arrastra media biblioteca de GNOME (nautilus/gnome-desktop) en un entorno que no es GNOME. Tampoco descomprime por sí mismo: es un frontend que le pasa el trabajo a los binarios de acá abajo.
    unrar             # RAR, que es el que no viene con nada de fábrica y el motivo habitual de que "no se puede abrir". OJO: sólo EXTRAE. Crear .rar necesita el binario propietario 'rar', que está en AUR y no se instala acá; para comprimir usá zip o 7z, que no tienen esa restricción.
    7zip              # 7z, y de paso lector de un montón de formatos más (cab, iso, msi, xz, wim). Es el 7-Zip oficial: reemplazó a p7zip, que ya NO existe en los repos de Arch, así que no vale copiar ese nombre de guías viejas.
    zip               # Crear y modificar .zip. 'unzip' (más abajo en esta misma lista, lo pide Mason de nvim) sólo extrae, así que sin este paquete la opción "Comprimir" del menú no puede generar zips.
    # tar, gzip, bzip2, xz, zstd, lz4 y cpio ya están en el sistema base, así que los
    # .tar.gz / .tar.xz / .tar.zst y los .rpm funcionan sin agregar nada.
    # Los formatos raros que xarchiver también soporta (lzop, lzip, lrzip, arj, lha, deb)
    # quedan afuera a propósito; si algún día aparece uno: 'pacman -Si xarchiver' lista en
    # "Optional Deps" qué paquete instalar para cada uno.
    imv               # Visor de imágenes nativo de Wayland, controlado por teclado (n/p para navegar, +/- zoom, q para salir). Es el habitual en setups de Hyprland/sway por ser mínimo. Queda como predeterminado para imágenes sin pasos extra: las asociaciones vienen dentro del mimeapps.list que enlaza la sección 9.
    zathura           # Visor de documentos minimalista con teclas tipo vim (j/k para desplazar, / para buscar, q para salir). Queda como alternativa en "Abrir con" para PDF vía mimeapps.list; el abridor por defecto es evince.
    zathura-pdf-poppler # OBLIGATORIO: zathura por sí solo NO abre ningún archivo, necesita un plugin de backend. Se elige poppler sobre mupdf porque este último arrastra tesseract con sus datos de OCR, innecesario para leer PDFs.
    evince            # Lector de PDF con interfaz gráfica (paneles, miniaturas, búsqueda, anotaciones de texto). Queda como predeterminado para PDF vía mimeapps.list, reemplazando a zathura; su .desktop es org.gnome.Evince.desktop.
    mpv               # Reproductor de video y audio, nativo de Wayland y controlado por teclado (espacio pausa, flechas saltan, f pantalla completa, q sale). Queda asociado a los formatos de video vía mimeapps.list, y su config (dotconfig/mpv/mpv.conf, enlazada en la sección 9) le prende el perfil de calidad y la decodificación por hardware, que mpv trae apagada de fábrica. Si alguna vez querés una interfaz gráfica, celluloid y haruna son frontends sobre este mismo motor.
    libreoffice-fresh # Suite ofimática. La variante 'fresh' trae las versiones nuevas; 'libreoffice-still' es la conservadora, si preferís estabilidad sobre funciones. No se instala el paquete de idioma (libreoffice-fresh-es) porque el locale de este equipo es en_US.
    gimp              # Editor de imágenes. NO se asocia a los tipos de imagen a propósito: esos abren con imv, que es el visor; solo .xcf (image/x-xcf) abre directo en GIMP, porque ningún visor lo lee. Para el resto, GIMP queda en el menú "Abrir con" de Thunar.
    obsidian          # Base de conocimiento sobre archivos Markdown locales.
    dbeaver           # Cliente SQL universal (Eclipse/SWT sobre GTK3). Corre en Wayland NATIVO sin tocar nada: no le pongas GDK_BACKEND=x11, que a escala 2x lo dejaría borroso. Ver docs/linux/dbeaver.md.
    jre25-openjdk     # Java runtime for dbeaver. DBeaver 26.3 refuses to start below Java 25 (osgi.requiredJavaVersion=25 in its dbeaver.ini), although the package still declares java-runtime>=21. The LTS is pinned, not the rolling jre-openjdk, to stay close to what upstream tests. JRE, not JDK: it only has to run, not compile.
    brightnessctl     # Utilidad para controlar el brillo de la pantalla (ideal para laptops con teclas multimedia).
    power-profiles-daemon # Expone los perfiles performance/balanced/power-saver y los aplica al platform_profile ACPI y al EPP del intel_pstate. Waybar lo muestra con el módulo 'power-profiles-daemon'. NO instalar junto con tlp: se pisan entre sí.
    python-gobject    # Dependencia OPCIONAL de power-profiles-daemon pero obligatoria acá: sin ella 'powerprofilesctl' no arranca (ModuleNotFoundError: gi.repository) y power-profile-sync no puede cambiar el perfil.
    pamixer           # Controlador de volumen por línea de comandos, excelente para enlazarlo a los atajos de teclado.
    satty             # Herramienta moderna de anotación de capturas de pantalla (se usa con hyprshot en hyprland.lua).
    hyprshot          # Wrapper de grim+slurp para capturas de pantalla; usado en el bind de screenshot de hyprland.lua.
    bluetui           # TUI para gestionar dispositivos Bluetooth (on-click del módulo bluetooth en Waybar).
    playerctl         # Controla la reproducción multimedia (play/pause/next/prev) desde las teclas multimedia.
    wiremix           # Mezclador de audio en TUI (on-click del módulo de volumen en Waybar). Reemplaza a pavucontrol: cubre las mismas cinco pestañas -- incluida 'configuration', la de perfiles de tarjeta (A2DP/HSP, analógico/HDMI) que los mixers de terminal suelen no traer -- y habla PipeWire nativo en vez de pasar por la capa de compatibilidad PulseAudio.
    btop              # Monitor de recursos moderno en la terminal (on-click del módulo de CPU en Waybar).
    htop              # Monitor de procesos clásico en la terminal (on-click del módulo de memoria en Waybar).
    jq                # Procesador de JSON en la terminal; kb_layout.sh lo usa para leer la salida de 'hyprctl -j'.
    zram-generator    # Kept installed but INACTIVE: etc/systemd/zram-generator.conf has no [zramN] section, so no zram device is created. Compressed swap is zswap now (scripts/apply-zswap.sh, section 15); the package stays so that 'apply-zswap.sh rollback' can bring zram back without installing anything.
    inotify-tools     # Provee 'inotifywait'; auto-reload.sh lo usa para recargar Waybar al guardar cambios en su config.
    psmisc            # Provee 'killall'; bin_configs/waybar-reload lo usa para reiniciar la barra (SIGUSR2 crashea en waybar 0.15, ver ese script).
    neovim            # Editor de texto; su configuración se enlaza desde config_files/dotconfig/nvim en la sección 9.
    zed               # Editor gráfico de código (Rust/GPUI, ex-Atom team). Está en 'extra', no en AUR, así que se instala con el resto y se actualiza con el sistema. Queda asociado a los archivos de texto y código vía mimeapps.list (text/plain, python, go, rust, json, yaml, toml, ...); neovim sigue siendo el editor de terminal. El .desktop es 'dev.zed.Zed.desktop' y su Exec es 'zeditor', no 'zed'.
    tmux              # Multiplexor de terminal; su configuración se enlaza desde config_files/tmux.conf en la sección 9.
    lazygit           # Interfaz TUI para git; simplifica staging, commits, ramas y rebases desde la terminal.
    fzf               # Buscador difuso (fuzzy finder) para la terminal; también lo usa el plugin fzf de nvim.
    glow              # Renderiza Markdown en la terminal (tablas alineadas, encabezados). Lo usa el atajo SUPER + A para mostrar docs/hyprland/README.md; sin él, ese atajo cae a 'less' y se ve el markdown crudo.
    ueberzugpp        # Dibuja imágenes dentro de la terminal. Lo usa la función 'imgs' de zshrc.local para previsualizar imágenes en fzf.
    ripgrep           # Grep ultrarrápido; Telescope de nvim lo necesita para live_grep.
    fd                # Alternativa moderna a find; Telescope de nvim lo usa para find_files.
    bat               # 'cat' con resaltado de sintaxis y numeración; lo usa el preview del widget Ctrl-G (grep en vivo) de zshrc.local. Si falta, ese preview cae a 'sed' sin resaltado.
    unzip             # Descompresor ZIP; Mason (nvim) lo necesita para extraer los LSPs que descarga.
    nodejs            # Runtime de JavaScript; requerido por varios LSPs que instala Mason (ts_ls, pyright, etc.).
    npm               # Gestor de paquetes de Node; Mason lo usa para instalar LSPs basados en Node.
    go                # Compilador de Go. Hace falta para 'nvim-dap-go' (debugging de Go) y porque el handler de gopls está DESHABILITADO a propósito en dotconfig/nvim/lua/plugins/init.lua, o sea que Mason no lo instala: gopls se pone a mano en la sección 14 y queda en ~/go/bin, que zshrc.local agrega al PATH. Lo mismo vale para cualquier binario de Go instalado así (templ, air, etc.).
    delve             # Debugger de Go; provee 'dlv', que es el backend que arranca 'nvim-dap-go' (dotconfig/nvim/lua/plugins/dap.lua). Viene de pacman y no de 'go install' porque está en los repos oficiales: así se actualiza con el resto del sistema en vez de quedar congelado en la versión que uno bajó a mano. Sin él, poner un breakpoint en un archivo .go falla al lanzar la sesión.
    python            # Intérprete de Python. Ya entra solo como dependencia de medio sistema (ufw, libreoffice, python-gobject...), pero se lista explícito por el mismo motivo que avahi: que en una instalación limpia quede marcado como instalado a propósito y no se lo lleve por delante un 'pacman -Rns' de alguno de esos paquetes. Ojo: eso vale para una instalación limpia. Si en el equipo ya estaba como dependencia, '--needed' lo saltea y NO le cambia la marca; para eso hay que correr 'pacman -D --asexplicit python' a mano.
    python-pip        # Provee el comando 'pip' fuera de un virtualenv. OJO con PEP 668: en Arch, tanto 'pip install' como 'pip install --user' fallan a propósito con "externally-managed-environment", para que pip no le pise archivos a pacman; hay que pasar --break-system-packages (desaconsejado) o usar un venv. Adentro de un venv NO hace falta este paquete: 'python -m venv' ya trae su propio pip vía ensurepip, que es el flujo que documenta dotconfig/nvim/GUIDE.md para debugpy.
    python-pipx       # Instala APLICACIONES de Python (no librerías) cada una en su propio virtualenv, y linkea el ejecutable en ~/.local/bin, que ya está en el PATH vía zshrc.local. Es la salida al PEP 668 de arriba para una herramienta de línea de comandos: 'pipx install diff-cover' anda donde 'pip install diff-cover' se niega. Antes de recurrir a pipx conviene buscar el paquete en los repos ('pacman -Ss python-<nombre>'): si está, ese se actualiza con el sistema. pipx queda para lo que no está empaquetado.
    tree-sitter-cli   # Compilador de parsers de Tree-sitter; nvim-treesitter lo necesita para instalar gramáticas.
    # --- Formateadores que declara conform.nvim (dotconfig/nvim/lua/plugins/format.lua) ---
    # Nadie los instalaba: mason-lspconfig sólo baja LSPs y no hay mason-tool-installer.
    # Como format_on_save usa lsp_format = "fallback", la falta no da error: simplemente
    # no se formatea, o se formatea distinto de lo declarado. El caso peor es Python,
    # donde pyright no formatea nada y el fallback no aporta.
    go-tools          # Provee 'goimports' (el paquete trae además stringer, callgraph, etc.). Es el primer formateador de Go en conform. gopls formatea igual vía el fallback LSP, pero eso NO agrega ni saca imports, que es justo lo que aporta goimports.
    gofumpt           # Segundo formateador de Go en conform. gopls lo trae embebido (gofumpt = true en lsp-settings.lua), pero conform invoca el BINARIO, así que hace falta igual.
    staticcheck       # Linter extra de Go, listado como prerequisito en dotconfig/nvim/GUIDE.md. Dentro de nvim no cambia nada -- gopls ya usa sus analizadores embebidos con staticcheck = true --; esto es para correrlo a mano desde la terminal.
    python-black      # Formateador de Python de conform. Sin él, guardar un .py no formatea NADA: pyright no tiene formateador, así que el fallback a LSP no cubre este caso.
    python-isort      # Ordena los imports de Python; corre antes que black en conform.
    stylua            # Formateador de Lua de conform (o sea, para editar esta misma config de nvim).
    prettier          # Formateador de conform para TS/JS/CSS/HTML/JSON/YAML/Markdown/GraphQL. En TS/JS el fallback a ts_ls tapa parte del hueco; en CSS, YAML y Markdown no hay nada detrás.
    # --- Herramientas de desarrollo ---
    man-db            # El comando 'man'. NO viene con base ni con base-devel: sin esto 'man ls' falla y uno se entera en el peor momento.
    man-pages         # Las páginas de manual de Linux propiamente dichas (secciones 2, 3, 7...). man-db es el lector; sin este paquete hay lector pero casi nada que leer.
    github-cli        # Provee 'gh': PRs, issues y reviews desde la terminal. Autenticar una vez con 'gh auth login'.
    direnv            # Carga y descarga variables de entorno al entrar y salir de un directorio (.envrc). Encaja con el flujo de virtualenv por proyecto que documenta GUIDE.md: un '.envrc' con 'layout python' activa el venv solo al hacer cd. OJO: sin el hook en la shell no hace absolutamente nada; ese hook está en zshrc.local.
    python-debugpy    # Debugger de Python. OJO: para que los breakpoints funcionen, debugpy tiene que estar en el MISMO intérprete que corre la app, o sea dentro del venv del proyecto ('python -m pip install debugpy' con el venv activado). Este paquete del sistema sólo cubre el camino de respaldo de dap.lua, cuando no hay venv y cae a 'python3'.
    python-pytest     # Corredor de tests de Python; dap.lua fija test_runner = "pytest". Aplica la misma advertencia que debugpy: en un proyecto con venv, el pytest que vale es el del venv.
    zsh               # Shell principal del usuario (se configura como shell por defecto en la sección 11).
    gvfs              # Capa de montaje virtual; permite a Thunar montar USBs, ver la papelera y unidades de red.
    gvfs-mtp          # Soporte MTP para gvfs; permite a Thunar acceder a celulares Android.
    xdg-user-dirs     # Crea los directorios estándar del usuario (~/Descargas, ~/Documentos, etc.).
    perl-file-mimeinfo # Provee el comando 'mimetype', y con eso alinea el 'xdg-open' de la TERMINAL con el resto del escritorio. Sin él, 'xdg-open archivo.md' abre Zed aunque mimeapps.list diga glow: bajo Hyprland, xdg-mime no reconoce el entorno y cae a su rama genérica, que detecta el tipo con 'file --mime-type'. Y 'file' mira el CONTENIDO, así que un .md le da text/plain (-> el handler de text/plain, Zed). Thunar y 'gio' nunca pasan por ahí -- usan GLib, que resuelve por EXTENSIÓN: '*.md' pesa 50 para text/markdown contra 10 de dos globs de ROMs de Sega Genesis que comparten la extensión, así que gana markdown. La rama genérica prefiere 'mimetype' sobre 'file' si existe, y 'mimetype' resuelve por glob igual que GLib. Vale para todos los tipos, no sólo markdown: cualquier formato que sea texto por dentro (.json, .yaml, .lua, .go...) tiene el mismo problema.
    cliphist          # Historial del portapapeles para Wayland; sin él, lo copiado muere al cerrar la app de origen.
    cups              # Servidor de impresión. Arrastra cups-filters (los conversores que traducen el PDF que manda la app al formato que entiende la impresora).
    ghostscript       # Rasteriza el PDF a PWG-Raster/PCLm. Es sólo 'Optional Deps' de cups-filters ("for non-PDF printers"), así que pacman NO lo instala solo, pero hace falta para cualquier impresora que no acepte PDF nativo (la mayoría de las láser baratas: su 'pdl=' lista PCLm/urf pero no application/pdf). Sin él el fallo es silencioso y confuso: CUPS acepta el trabajo, lo encola y recién ahí muere con "universal filter failed".
    avahi             # Descubrimiento de servicios en la red local por mDNS/DNS-SD: es quien encuentra la impresora wifi sin que tengas que saber su IP. Ya viene como dependencia de cups, pero se lista explícito para que quede marcado como instalado a propósito y un futuro 'pacman -Rns cups' no se lo lleve.
    nss-mdns          # Enchufa avahi al resolvedor de nombres del sistema (ver el parche de nsswitch.conf en la sección 7). avahi por sí solo hace el DESCUBRIMIENTO, pero sin esto un 'ipp://IMPRESORA.local' no resuelve y la cola de impresión queda apuntando a un nombre muerto. Es lo que permite usar el hostname en vez de la IP, que el DHCP puede cambiar.
    system-config-printer # GUI para añadir y gestionar impresoras: Hyprland no trae panel de impresoras propio. La alternativa sin instalar nada es la interfaz web de CUPS en http://localhost:631.
    ufw               # Firewall sencillo; se activa en la sección 7 con política deny-incoming/allow-outgoing.
    spotify-launcher  # Descarga y mantiene actualizado el cliente oficial de Spotify desde el repositorio propio de Spotify.
    # --- Lua para módulos custom de Waybar ---
    lua-dkjson        # Codificador/decodificador JSON puro en Lua; lo usa submap.lua para generar la salida JSON de waybar.
    lua-socket        # Extensión de sockets para Lua (Unix domain sockets); lo usa submap.lua para escuchar los eventos de Hyprland en .socket2.sock.
    # --- Lua + ncurses para la TUI de monitores (bin_configs/monitor-setup) ---
    lua54             # Intérprete Y cabeceras de Lua 5.4: provee /usr/bin/lua5.4 (el shebang de monitor-setup) y /usr/include/lua5.4. El binding C de la LTUI vendoreada se compila contra esas cabeceras; el paquete 'lua' no las trae.
    ncurses           # Librería curses; el binding ltui/lcurses.so linkea '-lcurses'. Ya baja como dependencia de foot, se lista explícito para no depender de ese árbol.
    # --- File openers (bin_configs/find-file, bin_configs/recent-files) ---
    xdg-utils         # Provides 'xdg-open' and 'xdg-mime': find-file uses them to open with the default app, to warn when a type has no handler, and to resolve the http(s) handler that opens clipboard URLs. It usually arrives as a transitive dependency; listed explicitly so the openers do not depend on that tree.
    glib2             # Provides 'gio': recent-files uses 'gio trash' to move a file to the trash. Usually present as a GTK dependency; listed explicitly for the same reason.
    # --- Quickshell (venv OSD del dictado + visores de CPU y perfil de energía) ---
    quickshell        # QtQuick toolkit for desktop shells. Two uses here: the voxtype dictation OSD ([osd] frontend = "quickshell") and dotconfig/quickshell/visors, the CPU and power-profile panels behind the Waybar cpu / custom/power-profile on-clicks (bin_configs/cpu-visor, bin_configs/power-visor).
    # --- custom_software/ (apps we build ourselves) ---
    rust              # Toolchain (cargo) used to build custom_software/meeting-tui, the meeting panel behind SUPER+SHIFT+M; section 9 compiles it into the repo's bin/. Without this package that bind has no binary.
)
sudo pacman -S --needed --noconfirm "${paquetes_utilidades[@]}"

# ==========================================
# 6. FUENTES, TIPOGRAFÍAS Y APARIENCIA
# ==========================================
echo "-> Instalando fuentes tipográficas e iconos esenciales..."
paquetes_apariencia=(
    otf-font-awesome            # Fuente de iconos muy utilizada por Waybar para mostrar el wifi, batería, volumen, etc.
    ttf-nerd-fonts-symbols      # Glifos e iconos adicionales de la colección Nerd Fonts para desarrollo y terminal.
    ttf-jetbrains-mono-nerd     # Tipografía monoespaciada ideal para programar y usar en la terminal Ghostty.
    ttf-jetbrains-mono          # Provee la familia exacta "JetBrains Mono" que piden hyprlock.conf y waybar/style.css (la Nerd registra otro nombre; en Fedora esa familia ya existe).
    papirus-icon-theme          # Un paquete de iconos GTK moderno, limpio y muy popular en la comunidad.
    adw-gtk-theme               # Tema GTK3 'adw-gtk3-dark' que hyprland.lua activa vía gsettings en el autostart.
    lxappearance                # Herramienta gráfica sencilla para cambiar el tema oscuro/claro, iconos y cursores GTK.
)
sudo pacman -S --needed --noconfirm "${paquetes_apariencia[@]}"

# ==========================================
# 7. ACTIVACIÓN DE SERVICIOS DEL SISTEMA
# ==========================================
echo "-> Habilitando servicios del sistema..."
sudo systemctl enable NetworkManager.service         # Gestor de red al arrancar. Sin '--now' a propósito: si la conexión actual la maneja otro servicio (iwd, dhcpcd), arrancar NM aquí podría cortar la red a mitad del script.
sudo systemctl enable --now bluetooth.service        # Necesario para que bluez funcione y bluetui pueda gestionar dispositivos.
sudo systemctl enable ly@tty1.service                     # Pantalla de login TUI al arrancar. Sin '--now' a propósito: arrancarlo ahora tomaría la TTY en plena instalación.
sudo systemctl enable --now fstrim.timer             # TRIM semanal del SSD; mantiene el rendimiento del disco a largo plazo.
sudo systemctl enable --now ufw.service              # Arranca el firewall en cada boot.
sudo systemctl enable --now power-profiles-daemon.service  # Demonio de perfiles de energía. Sin 'enable' explícito sólo se activaría por D-Bus bajo demanda y no estaría listo al bootear.
sudo systemctl enable --now fwupd-refresh.timer       # Baja periódicamente los metadatos de LVFS. Se habilita el .timer y NO fwupd.service a propósito: el demonio se levanta por D-Bus cuando corres 'fwupdmgr'. Sin este timer, 'fwupdmgr get-updates' no ve nada hasta que hagas un 'fwupdmgr refresh' a mano.

# --- Impresión (avahi descubre la impresora en la red, cups la gestiona) ---
# systemd-resolved TAMBIÉN implementa mDNS y por defecto lo trae activado. Con los dos
# demonios respondiendo en el puerto 5353 el descubrimiento sale intermitente y ambos
# intentan publicar el mismo nombre .local. Se le apaga a resolved y se deja el mDNS en
# manos de avahi, que es el que CUPS consulta por D-Bus para listar impresoras.
sudo install -d /etc/systemd/resolved.conf.d
printf '[Resolve]\nMulticastDNS=no\n' | sudo tee /etc/systemd/resolved.conf.d/10-mdns-a-avahi.conf > /dev/null
# El restart va condicionado: en una instalación limpia resolved puede estar instalado
# pero sin arrancar, y un 'restart' a secas lo levantaría (cambiando el resolvedor DNS
# del sistema a mitad del script). Si no corre, el drop-in ya queda escrito para cuando arranque.
if systemctl is-active --quiet systemd-resolved.service; then
    sudo systemctl restart systemd-resolved.service
fi
# Con el mDNS de resolved apagado, los nombres .local dejan de resolver salvo que se
# enganche avahi al NSS. Este parche mete mdns_minimal al principio de la línea 'hosts:'
# de /etc/nsswitch.conf: sólo contesta nombres .local y para el resto devuelve UNAVAIL,
# así que el resto de la cadena (resolve, files, dns) sigue funcionando igual.
# El grep hace el paso idempotente: correr el script dos veces no duplica la entrada.
if ! grep -q 'mdns_minimal' /etc/nsswitch.conf; then
    sudo cp /etc/nsswitch.conf /etc/nsswitch.conf.bak.$(date +%Y%m%d%H%M%S)
    sudo sed -i -E 's/^(hosts:[[:space:]]*)/\1mdns_minimal [NOTFOUND=return] /' /etc/nsswitch.conf
    echo "-> nsswitch.conf: añadido mdns_minimal (respaldo con timestamp al lado)."
fi

sudo systemctl enable --now avahi-daemon.service     # Descubrimiento mDNS/DNS-SD; sin él la impresora wifi no aparece en la lista.
sudo systemctl enable --now cups.socket              # Se habilita el .socket y NO el .service a propósito: systemd levanta cupsd sólo cuando algo imprime o abre la GUI, en vez de tenerlo corriendo siempre.

sudo ufw allow 5353/udp comment 'mDNS: descubrimiento de impresoras y servicios en la LAN'  # La política deny-incoming descarta las respuestas mDNS (llegan como multicast, no como respuesta a una conexión saliente rastreada), así que sin esta regla la impresora nunca se descubre.
sudo ufw --force enable                              # Activa ufw con la política por defecto: bloquear entrante, permitir saliente.
sudo timedatectl set-ntp true                        # Sincronización de hora por NTP; un reloj desviado rompe TLS y las firmas de git/pacman.

# Servicios de audio: son de USUARIO (no del sistema), por eso van con 'systemctl --user' y sin sudo.
# PipeWire debe correr dentro de la sesión del usuario para tener acceso a su dispositivo de audio y a su dbus.
echo "-> Habilitando los servicios de audio de PipeWire para el usuario..."
if systemctl --user is-system-running &>/dev/null || [ -S "/run/user/$UID/bus" ]; then
    systemctl --user enable --now pipewire.service       # Servidor de audio/video principal.
    systemctl --user enable --now pipewire-pulse.service # Capa de compatibilidad con PulseAudio (navegadores, Discord, y todo lo que hable el protocolo de PulseAudio).
    systemctl --user enable --now wireplumber.service    # Gestor de sesiones; sin él PipeWire arranca pero no enruta ningún dispositivo.
else
    # Puede pasar si se corre desde una sesión sin gestor systemd --user (p. ej. un
    # 'su - usuario' sin login completo). El caso chroot ya lo cortan los prechequeos.
    echo "-> AVISO: no hay sesión de usuario systemd activa; no se pudieron habilitar los servicios de PipeWire."
    echo "   Ejecuta esto tras iniciar sesión: systemctl --user enable --now pipewire.service pipewire-pulse.service wireplumber.service"
fi

# ==========================================
# 8. CLONADO DE DOTFILES (config_files)
# ==========================================
echo "-> Clonando el repositorio de dotfiles en ~/config_files..."
clonar_dotfiles() {
    # accept-new: acepta el fingerprint de GitHub en la primera conexión sin el prompt interactivo yes/no.
    # Intenta por SSH (requiere que tu llave esté cargada en GitHub); si falla, cae a HTTPS de solo lectura.
    if ! GIT_SSH_COMMAND="ssh -o StrictHostKeyChecking=accept-new" git clone git@github.com:rmvaldesd/config_files.git "$HOME/config_files"; then
        echo "-> Clonado por SSH falló (¿llave SSH sin configurar?). Intentando por HTTPS..."
        git clone https://github.com/rmvaldesd/config_files.git "$HOME/config_files"
        echo "-> AVISO: quedó clonado por HTTPS. Para poder hacer push, configura tu llave SSH y ejecuta:"
        echo "          git -C ~/config_files remote set-url origin git@github.com:rmvaldesd/config_files.git"
    fi
}

if [ -d "$HOME/config_files" ]; then
    if git -C "$HOME/config_files" rev-parse --git-dir > /dev/null 2>&1; then
        # Ser un repo git no alcanza: si es OTRO repo que casualmente se llama igual,
        # saltarse el clonado haría morir las secciones 9-10 a mitad de camino (install
        # de archivos inexistentes), dejando la instalación parcial que set -e evita.
        remoto=$(git -C "$HOME/config_files" remote get-url origin 2>/dev/null || true)
        case "$remoto" in
            *rmvaldesd/config_files*)
                echo "-> ~/config_files ya existe y es el repo de dotfiles; se omite el clonado."
                ;;
            *)
                respaldo="$HOME/config_files.ajeno.$(date +%Y%m%d%H%M%S)"
                mv "$HOME/config_files" "$respaldo"
                echo "-> ~/config_files existía pero su remoto es '$remoto', no el repo de dotfiles; respaldado como $respaldo"
                clonar_dotfiles
                ;;
        esac
    else
        # Un clone anterior que quedó a medias dejaría los symlinks apuntando a contenido incompleto
        respaldo="$HOME/config_files.corrupto.$(date +%Y%m%d%H%M%S)"
        mv "$HOME/config_files" "$respaldo"
        echo "-> ~/config_files existía pero no era un repositorio git válido; respaldado como $respaldo"
        clonar_dotfiles
    fi
else
    clonar_dotfiles
fi

# ==========================================
# 9. ENLACES SIMBÓLICOS DE CONFIGURACIÓN
# ==========================================
echo "-> Creando enlaces simbólicos de los dotfiles..."
mkdir -p "$HOME/.config"

# Enlaza cada directorio de config_files/dotconfig dentro de ~/.config.
# El guard de existencia permite sumar o quitar directorios del repo sin tocar este
# script: los que no estén en dotconfig/ simplemente se saltean.
for dir in nvim hypr waybar rofi mako ghostty foot git mpv voxtype quickshell; do
    origen="$HOME/config_files/dotconfig/$dir"
    [ -d "$origen" ] || continue
    destino="$HOME/.config/$dir"
    # Si ya existe una config real (no un symlink), se respalda con timestamp para no perder nada
    # ni corromper respaldos previos (mv sobre un .bak existente lo anidaría adentro)
    if [ -e "$destino" ] && [ ! -L "$destino" ]; then
        respaldo="${destino}.bak.$(date +%Y%m%d%H%M%S)"
        mv "$destino" "$respaldo"
        echo "-> $destino ya existía; respaldado como $respaldo"
    fi
    ln -sfn "$origen" "$destino"
    echo "-> Enlazado: $destino -> ~/config_files/dotconfig/$dir"
done

# Perfil de bloqueo de pantalla por defecto (hypridle).
#
# profiles/active.conf es un symlink al perfil elegido y NO está versionado (va en
# .gitignore): es estado de esta máquina, no configuración común. Por eso un clon
# recién bajado no lo trae y hay que crearlo acá.
#
# Sin él hypridle igual arranca seguro -- cae en los valores inline de hypridle.conf,
# que son los de oficina -- pero loguea un error de 'source= globbing' en cada inicio,
# y ese ruido taparía un error de config real más adelante. Mejor dejarlo explícito.
#
# Se elige OFFICE a propósito: ante la duda, el perfil más restrictivo (bloqueo a los
# 5 min en vez de 10). Cambiarlo después es 'hypridle-profile home'.
#
# El '-e' sigue el symlink, así que esto NO pisa una elección previa válida pero SÍ
# repone un enlace roto. Es idempotente: reejecutar el instalador no cambia tu perfil.
perfiles_hypr="$HOME/config_files/dotconfig/hypr/profiles"
if [ -d "$perfiles_hypr" ] && [ ! -e "$perfiles_hypr/active.conf" ]; then
    ln -sfn "office.conf" "$perfiles_hypr/active.conf"
    echo "-> Perfil de bloqueo inicial: office (cambialo con 'hypridle-profile home')"
fi

# Enlaza las asociaciones de archivos (qué app abre cada tipo de archivo).
# Va aparte del loop de arriba porque ese enlaza directorios y esto es un archivo suelto
# dentro de ~/.config. Verificado que 'xdg-mime default' y Thunar escriben A TRAVÉS del
# symlink en vez de reemplazarlo, así que los cambios que hagas desde la GUI quedan
# versionados solos.
if [ -e "$HOME/.config/mimeapps.list" ] && [ ! -L "$HOME/.config/mimeapps.list" ]; then
    respaldo="$HOME/.config/mimeapps.list.bak.$(date +%Y%m%d%H%M%S)"
    mv "$HOME/.config/mimeapps.list" "$respaldo"
    echo "-> ~/.config/mimeapps.list ya existía; respaldado como $respaldo"
fi
ln -sfn "$HOME/config_files/mimeapps.list" "$HOME/.config/mimeapps.list"
echo "-> Enlazado: ~/.config/mimeapps.list -> ~/config_files/mimeapps.list"

# A partir de acá, los archivos fuente viven en launchers/ (raíz del repo): son
# arreglos de lanzadores de apps de terceros (Spotify, teams-for-linux) que por lo
# demás no tienen nada en común con dotconfig/ ni con bin_configs/, así que se
# agruparon en su propia carpeta en vez de quedar sueltos en la raíz del repo.
#
# Enlaza la config de spotify-launcher, que le pasa a Spotify los flags de Ozone
# para que arranque en Wayland nativo en vez de XWayland (si no, con el monitor a
# escala 2 se ve borroso). Otro archivo suelto en ~/.config, igual que el de arriba.
# El porqué está en docs/linux/spotify.md.
if [ -e "$HOME/.config/spotify-launcher.conf" ] && [ ! -L "$HOME/.config/spotify-launcher.conf" ]; then
    respaldo="$HOME/.config/spotify-launcher.conf.bak.$(date +%Y%m%d%H%M%S)"
    mv "$HOME/.config/spotify-launcher.conf" "$respaldo"
    echo "-> ~/.config/spotify-launcher.conf ya existía; respaldado como $respaldo"
fi
ln -sfn "$HOME/config_files/launchers/spotify-launcher.conf" "$HOME/.config/spotify-launcher.conf"
echo "-> Enlazado: ~/.config/spotify-launcher.conf -> ~/config_files/launchers/spotify-launcher.conf"

# Enlaza la config de teams-for-linux, que hace que la X CIERRE la app en vez de
# esconderla a la bandeja del sistema. Esta barra (waybar) no tiene módulo 'tray',
# así que sin esto la ventana se esconde a una bandeja que no existe: queda invisible
# y sin forma de recuperarla, con los procesos vivos. El porqué está en docs/linux/teams.md.
#
# Va enlazado archivo por archivo y NO como directorio, a diferencia del loop de más
# arriba: ~/.config/teams-for-linux es también el user-data-dir de Electron (Cache,
# Cookies, Session Storage). Enlazar el directorio completo al repo metería la sesión
# y los cachés adentro del control de versiones.
#
# El mkdir es necesario porque ese directorio recién existe después de la primera
# corrida de la app, y en un equipo nuevo el instalador va antes.
mkdir -p "$HOME/.config/teams-for-linux"
if [ -e "$HOME/.config/teams-for-linux/config.json" ] && [ ! -L "$HOME/.config/teams-for-linux/config.json" ]; then
    respaldo="$HOME/.config/teams-for-linux/config.json.bak.$(date +%Y%m%d%H%M%S)"
    mv "$HOME/.config/teams-for-linux/config.json" "$respaldo"
    echo "-> config.json de teams-for-linux ya existía; respaldado como $respaldo"
fi
ln -sfn "$HOME/config_files/launchers/teams-for-linux.config.json" "$HOME/.config/teams-for-linux/config.json"
echo "-> Enlazado: ~/.config/teams-for-linux/config.json -> ~/config_files/launchers/teams-for-linux.config.json"

# Enlaza los .desktop del repo (teams-for-linux, glow, bluetui, ...) en
# ~/.local/share/applications. applications/ mapea ahí, y ese directorio gana a
# /usr/share/applications cuando el archivo se llama igual: así los overrides sobreviven
# a los upgrades del paquete, que reescriben el de /usr/share.
#
# El loop mecánico vive en scripts/link-applications.sh (crea el symlink, respalda el
# .desktop suelto que encuentre y refresca mimeinfo.cache), el mismo patrón que
# link-bins.sh: idempotente y reutilizable suelto para enganchar un .desktop nuevo sin
# reinstalar:
#   bash ~/config_files/scripts/link-applications.sh
bash "$HOME/config_files/scripts/link-applications.sh"

# El de teams-for-linux es un OVERRIDE: lo arranca en Wayland NATIVO. El del paquete
# trae '--ozone-platform=x11', y con eDP-1 a escala 2 XWayland se renderiza a 1x
# estirado a 2x: todo borroso. El porqué está en docs/linux/teams.md.
#
# Nuestra copia es COMPLETA del .desktop del paquete con una sola línea cambiada (el
# Exec), así que también congela los demás campos: Icon, StartupWMClass, el handler de
# x-scheme-handler/msteams y Categories. Si un upgrade de teams-for-linux cambia alguno
# de esos, nuestra copia lo pisaría en silencio y nadie se enteraría. Este chequeo
# compara todo MENOS el Exec (la línea que cambiamos a propósito) y avisa. El '!' delante
# del diff lo pone en contexto de condición, así que el 'set -e' de arriba no aborta el
# instalador cuando hay diferencias.
desktop_paquete="/usr/share/applications/teams-for-linux.desktop"
if [ -f "$desktop_paquete" ]; then
    if ! diff -q <(grep -v '^Exec=' "$desktop_paquete") \
                 <(grep -v '^Exec=' "$HOME/config_files/applications/teams-for-linux.desktop") > /dev/null; then
        echo "!! OJO: el .desktop del paquete teams-for-linux cambió más allá del Exec."
        echo "   Compará y actualizá nuestra copia:"
        echo "   diff $desktop_paquete ~/config_files/applications/teams-for-linux.desktop"
    fi
fi

# Fuerza a Zoom a Wayland nativo (mismo síntoma que Spotify y teams-for-linux:
# a escala 2 XWayland se ve borroso), pero con un arreglo distinto porque Zoom es
# Qt6 y no Electron/CEF: decide el backend con la clave 'xwayland' de
# ~/.config/zoomus.conf, no con un flag ni con QT_QPA_PLATFORM. El porqué está en
# docs/linux/zoom.md.
#
# A diferencia de spotify-launcher.conf y teams-for-linux/config.json, este archivo
# NO se enlaza con 'ln -sfn': es el estado propio de Zoom (deviceID/MAC,
# currentMeetingId, email) y lo reescribe entero en cada corrida, así que un symlink
# metería esos datos al repo y Zoom pisaría el contenido de todos modos. Por eso el
# ajuste va con sed sobre el archivo real (o creándolo mínimo si todavía no existe,
# porque recién se genera al primer arranque de la app). Es idempotente.
if [ -e "$HOME/.config/zoomus.conf" ]; then
    if grep -q '^xwayland=true' "$HOME/.config/zoomus.conf"; then
        sed -i 's/^xwayland=true/xwayland=false/' "$HOME/.config/zoomus.conf"
        echo "-> ~/.config/zoomus.conf: xwayland puesto en false (Zoom pasa a Wayland nativo)."
    fi
else
    mkdir -p "$HOME/.config"
    printf '[General]\nxwayland=false\n' > "$HOME/.config/zoomus.conf"
    echo "-> Creado ~/.config/zoomus.conf con xwayland=false."
fi

# Enlaza la configuración de tmux directamente en el home
if [ -e "$HOME/.tmux.conf" ] && [ ! -L "$HOME/.tmux.conf" ]; then
    respaldo="$HOME/.tmux.conf.bak.$(date +%Y%m%d%H%M%S)"
    mv "$HOME/.tmux.conf" "$respaldo"
    echo "-> ~/.tmux.conf ya existía; respaldado como $respaldo"
fi
ln -sfn "$HOME/config_files/tmux.conf" "$HOME/.tmux.conf"
echo "-> Enlazado: ~/.tmux.conf -> ~/config_files/tmux.conf"

# Enlaza SÓLO las definiciones propias de zsh. ~/.zshrc no se versiona: lo genera
# oh-my-zsh desde su template en la sección 11, y ahí se le agrega el source de
# este archivo. Así las actualizaciones de oh-my-zsh no chocan con el repo.
if [ -e "$HOME/.zshrc.local" ] && [ ! -L "$HOME/.zshrc.local" ]; then
    respaldo="$HOME/.zshrc.local.bak.$(date +%Y%m%d%H%M%S)"
    mv "$HOME/.zshrc.local" "$respaldo"
    echo "-> ~/.zshrc.local ya existía; respaldado como $respaldo"
fi
ln -sfn "$HOME/config_files/zshrc.local" "$HOME/.zshrc.local"
echo "-> Enlazado: ~/.zshrc.local -> ~/config_files/zshrc.local"

# Instala las fuentes versionadas en el repo (Symbols Nerd Font para los iconos de Waybar).
# Es el mismo script que se usa en Fedora, así ambas máquinas ven exactamente los mismos glifos.
bash "$HOME/config_files/scripts/install-fonts.sh"

# Atajos de Thunar. NO se enlaza ~/.config/Thunar: accels.scm lo AUTO-GENERA GTK como volcado
# de su accel map (125 defaults comentados + lo que hayas cambiado), así que un symlink haría
# que GTK reescriba el repo. El repo guarda SÓLO los overrides
# (dotconfig/Thunar/accels-overrides.scm) y este script los fusiona en el archivo del usuario,
# de forma idempotente. Hoy agrega Ctrl+Shift+G ("ir a una ruta", el Cmd+Shift+G de macOS).
bash "$HOME/config_files/scripts/apply-thunar-accels.sh"

# Enlaza en /usr/local/bin todo lo ejecutable de bin_configs/, que en el PATH precede a
# /usr/bin (por eso el wrapper 'dbeaver' logra tapar al binario del paquete). Hoy son:
#   hyprshutdown  menú de apagado, lo llama el bind SUPER+CONTROL+ESC
#   dbeaver       wrapper que le sube el heap de 1 GB a 4 GB (ver docs/linux/dbeaver.md)
#   add-printer   asistente de impresoras de red; la sección 7 deja la infraestructura
#                 lista pero no crea ninguna cola, porque eso depende de tu red
#   clean-orphans limpieza de paquetes huérfanos
#   pick-window   selector de ventanas del workspace actual, bind SUPER+W
#   find-file     busca un archivo en ~ y lo abre con su app por defecto, bind SUPER+CONTROL+SPACE
#   recent-files  recent files menu (apps, downloads, screenshots, modified) with
#                 per-file actions (open, copy path, folder, terminal, trash), bind SUPER+ALT+SPACE
#   hypridle-profile  cambia entre los perfiles de bloqueo home/office. El symlink del
#                 perfil activo lo dejó unas líneas más arriba esta misma sección, así
#                 que al terminar el instalador los perfiles quedan andando solos.
#   gpumemwatch   muestrea memoria/errores/térmica de la GPU para comparar i915 vs xe.
#                 Acá sólo se enlaza; el timer de usuario que lo corre cada 5 min lo
#                 levanta la sección 15, que necesita este symlink ya creado.
#   monitor-setup TUI para configurar monitores externos por su EDID (bind SUPER+F2);
#                 su binding C lo compila el paso de abajo, no viene en el repo.
#   monitor-id    imprime la identidad EDID de cada monitor, lista para pegar como
#                 perfil en ~/.local_host_monitors.
#   voxtype-meeting  wrapper that swaps whisper.model to large-v3-turbo for a meeting and
#                 restores 'base' when it ends (this build ignores a per-run --model).
#   voxtype-state    Waybar helper for the custom/voxtype module; empty when voxtype is idle.
#   meeting-panel    opens meeting-tui in a floating foot window, replacing any panel already
#                 on screen; called by the SUPER+SHIFT+M bind and the Waybar voxtype icon.
#
# Va como script aparte y en un loop, y no como cinco 'ln' acá, para que sumar un
# ejecutable a bin_configs/ no requiera acordarse de tocar este archivo. El script
# excluye power-profile-sync, que la sección 10 instala COPIADO y no enlazado.
bash "$HOME/config_files/scripts/link-bins.sh"

# Compila el binding C de la LTUI vendoreada (bin_configs/ltui/lcurses.so) que usa la
# TUI 'monitor-setup'. El .so NO está en el repo (.gitignore): es específico de la
# versión de Lua/ncurses de la máquina, así que se compila en cada instalación (es
# rápido e idempotente). Necesita lua54 (cabeceras) + ncurses + gcc (base-devel, sección 1),
# los tres instalados más arriba. Si fallara, el instalador NO se aborta: monitor-setup
# queda sin arrancar hasta correr el script a mano.
if bash "$HOME/config_files/scripts/build-ltui.sh"; then
    echo "-> Binding de LTUI compilado (monitor-setup listo para SUPER+F2)."
else
    echo "WARN: no se pudo compilar bin_configs/ltui/lcurses.so; 'monitor-setup' no arrancará."
    echo "      Reintentá a mano:  bash ~/config_files/scripts/build-ltui.sh"
fi

# Build meeting-tui (Rust/ratatui), the meeting panel that SUPER+SHIFT+M opens. Its binary
# is machine-specific and not versioned, so it is compiled here into
# custom_software/meeting-tui/bin/. Needs cargo from the 'rust' package (section 5); if the
# build fails the installer does not abort, it just warns.
if command -v cargo >/dev/null 2>&1; then
    if make -C "$HOME/config_files/custom_software/meeting-tui" >/dev/null 2>&1; then
        echo "-> meeting-tui built (SUPER+SHIFT+M ready)."
    else
        echo "WARN: meeting-tui failed to build; retry with: make -C ~/config_files/custom_software/meeting-tui"
    fi
else
    echo "WARN: 'cargo' is missing, so meeting-tui (SUPER+SHIFT+M) was not built."
    echo "      Install Rust ('sudo pacman -S rust', or rustup), then: make -C ~/config_files/custom_software/meeting-tui"
fi

# Ajustes por-máquina de Hyprland (monitores, layout, mouse). ~/.local_host_settings
# NO está en el repo: es estado de esta máquina. El repo trae la plantilla con los
# defaults; si acá no existe el archivo todavía (primer arranque / clon nuevo) se copia
# y se deja en literal para que se edite a mano. Un clon existente NO toca el archivo:
# así las ediciones de cada equipo se respetan y no se pisan al actualizar el repo.
#
# hyprland.lua lo lee en cada arranque y en cada 'hyprctl reload'. Para que un cambio
# aplique: editá el archivo → hyprctl reload.
settings_origen="$HOME/config_files/templates/local_host_settings"
settings_destino="$HOME/.local_host_settings"
if [ -f "$settings_origen" ]; then
    if [ ! -f "$settings_destino" ]; then
        cp "$settings_origen" "$settings_destino"
        echo "-> Creado ~/.local_host_settings desde la plantilla (editá este archivo para configurar monitores y mouse de ESTA máquina; tus cambios no afectan al otro equipo)."
    else
        echo "-> ~/.local_host_settings ya existe; no se sobrescribe (ajustes locales respetados)."
    fi
else
    echo "WARN: no se encontró $settings_origen; ~/.local_host_settings usará los defaults de hyprland.lua."
fi

# Monitores externos por EDID. Mismo modelo que los settings de arriba pero para
# la lista de monitores: template en el repo, copia local en ~/.local_host_monitors
# que NUNCA se sobrescribe. hyprland.lua la lee en cada arranque/reload; si falta,
# los perfiles 'fallback' de hyprland.lua cubren cualquier monitor.
monitors_origen="$HOME/config_files/templates/local_host_monitors"
monitors_destino="$HOME/.local_host_monitors"
if [ -f "$monitors_origen" ]; then
    if [ ! -f "$monitors_destino" ]; then
        cp "$monitors_origen" "$monitors_destino"
        echo "-> Creado ~/.local_host_monitors desde la plantilla (editá este archivo para configurar los monitores externos de ESTA máquina)."
    else
        echo "-> ~/.local_host_monitors ya existe; no se sobrescribe (perfiles de monitor respetados)."
    fi
else
    echo "WARN: no se encontró $monitors_origen; los monitores externos usan los defaults de hyprland.lua."
fi

# ==========================================
# 10. CAMBIO AUTOMÁTICO DE PERFIL DE ENERGÍA
# ==========================================
# Va después de la sección 9 porque los archivos vienen del repo clonado en la 8.
#
# A diferencia de dotconfig/, estos archivos se COPIAN en vez de enlazarse:
#   - udev lee sus reglas antes de que se monte /home (que acá es el subvolumen
#     btrfs @home), así que un symlink a ~/config_files estaría roto justo en ese
#     momento y la regla no se cargaría nunca;
#   - la regla polkit y el script los consume root, y no deben vivir en una ruta
#     escribible por el usuario.
# Consecuencia: si editás estos archivos en el repo, hay que volver a correr esta
# sección para que el sistema los tome. Los 'install' son idempotentes.
echo "-> Configurando el cambio automático de perfil de energía..."

# Script que lee la fuente de alimentación y aplica el perfil que corresponde.
sudo install -Dm755 "$HOME/config_files/bin_configs/power-profile-sync" \
    /usr/local/bin/power-profile-sync

# Unit que ejecuta el script. Se dispara en tres momentos: al bootear
# (graphical.target), al despertar de la suspensión (suspend.target) y al
# conectar/desconectar el cargador (la regla udev de abajo).
sudo install -Dm644 "$HOME/config_files/etc/systemd/system/power-profile-sync.service" \
    /etc/systemd/system/power-profile-sync.service

# Regla udev: cualquier evento del cargador arranca la unit.
sudo install -Dm644 "$HOME/config_files/etc/udev/rules.d/99-power-profile-switch.rules" \
    /etc/udev/rules.d/99-power-profile-switch.rules

# Regla polkit: sin esto la unit recibe "denied". Corre como root pero sin sesión
# activa, y la política por defecto de switch-profile sólo permite allow_active.
sudo install -Dm644 "$HOME/config_files/etc/polkit-1/rules.d/49-power-profiles-root.rules" \
    /etc/polkit-1/rules.d/49-power-profiles-root.rules

sudo systemctl daemon-reload
sudo udevadm control --reload-rules

# 'enable' sólo crea los symlinks en graphical.target.wants y suspend.target.wants:
# es una operación de archivos que no falla. Va sin tolerancia a errores.
sudo systemctl enable power-profile-sync.service

# 'start' sí puede fallar (polkit todavía no releyó sus reglas, hardware sin perfiles,
# etc.) y con set -e eso abortaría la instalación entera dejando afuera oh-my-zsh, AUR
# y Claude Code. El perfil no es crítico y se corrige solo en el próximo boot o al
# mover el cargador, así que acá el error se tolera igual que en las secciones 12 y 13.
sudo systemctl start power-profile-sync.service || \
    echo "AVISO: no se pudo aplicar el perfil de energía ahora (se aplicará al reiniciar). Revisá con: systemctl status power-profile-sync.service"

# ==========================================
# 11. AJUSTES FINALES DE USUARIO
# ==========================================
echo "-> Aplicando ajustes finales..."
xdg-user-dirs-update                                 # Crea ~/Descargas, ~/Documentos, ~/Imágenes, etc. según el idioma del sistema.

# Instala oh-my-zsh (sólo el framework: se clona el repo, no se corre su instalador)
if [ ! -d "$HOME/.oh-my-zsh" ]; then
    echo "-> Instalando oh-my-zsh..."
    git clone --depth=1 https://github.com/ohmyzsh/ohmyzsh.git "$HOME/.oh-my-zsh"
fi

# ~/.zshrc queda como archivo REAL, no como symlink al repo: así oh-my-zsh (o su
# instalador oficial, si algún día lo corrés) puede actualizarlo sin pelearse con
# los dotfiles. Lo propio vive en ~/.zshrc.local, enlazado en la sección 9.
if [ -L "$HOME/.zshrc" ]; then
    # Viene del esquema anterior de este script, donde ~/.zshrc era symlink al repo.
    # No se pierde nada: lo propio ya está en zshrc.local.
    rm "$HOME/.zshrc"
    echo "-> ~/.zshrc era un symlink al repo (esquema viejo); se reemplaza por un archivo real."
fi
if [ ! -f "$HOME/.zshrc" ]; then
    cp "$HOME/.oh-my-zsh/templates/zshrc.zsh-template" "$HOME/.zshrc"
    echo "-> ~/.zshrc creado desde el template de oh-my-zsh."
fi

# Agrega el include una sola vez. Las comillas simples son a propósito: $HOME tiene
# que quedar literal en el archivo, no expandirse al escribirlo.
linea_include='[ -f "$HOME/.zshrc.local" ] && source "$HOME/.zshrc.local"'
if ! grep -qF "$linea_include" "$HOME/.zshrc"; then
    printf '\n# Definiciones propias versionadas en ~/config_files/zshrc.local\n%s\n' "$linea_include" >> "$HOME/.zshrc"
    echo "-> Agregado a ~/.zshrc el source de ~/.zshrc.local."
fi
if [ "$(getent passwd "$USER" | cut -d: -f7)" != "/usr/bin/zsh" ]; then
    sudo chsh -s /usr/bin/zsh "$USER"                # Deja zsh como shell por defecto del usuario.
    echo "-> Shell por defecto cambiado a zsh (aplica en el próximo login)."
fi

# ==========================================
# 12. PAQUETES DESDE AUR (VIA YAY)
# ==========================================
# Va al final a propósito: los builds de AUR se rompen con frecuencia y un fallo aquí no debe
# abortar el resto de la instalación (por eso además el error se tolera en vez de cortar con set -e).
# Nota: 'hyprshutdown' (invocado en hyprland.lua) no es un paquete instalable: es un script propio
# (bin_configs/hyprshutdown) que la sección 9 enlaza en /usr/local/bin.
# 'wpctl' viene incluido en wireplumber, 'gsettings' en glib2 y 'loginctl'/'systemctl' en systemd.
echo "-> Instalando paquetes desde AUR..."
paquetes_aur=(
    zoom             # Cliente oficial de videollamadas. El arreglo para que arranque en Wayland nativo (no XWayland) va aparte en la sección 9, sobre ~/.config/zoomus.conf; ver docs/linux/zoom.md.
    voxtype-bin      # Push-to-talk voice dictation for Wayland (daemon + OSD + CPU/GPU backends). Prebuilt AUR binary. Its config is versioned in dotconfig/voxtype (linked into ~/.config by section 9) and its models are downloaded just below; activation comes from Hyprland (SUPER+T -> 'voxtype record toggle') with the built-in hotkey disabled. The bar integration is the 'custom/voxtype' module in dotconfig/waybar.
)
yay -S --needed --noconfirm "${paquetes_aur[@]}" || \
    echo "AVISO: falló la instalación desde AUR; el resto del entorno quedó completo. Reintenta luego con: yay -S ${paquetes_aur[*]}"

# El daemon de voxtype (dictado por voz) corre como servicio de USUARIO, igual que los de
# PipeWire: necesita la sesión y el bucle de audio del usuario, no los del sistema.
# La unit viene en el paquete con 'preset: enabled', pero se habilita e inicia acá en forma
# explícita para no depender de los presets de cada paquete. El guard cubre el caso de que
# la instalación AUR de arriba haya fallado: sin binario no hay nada que habilitar.
if command -v voxtype &>/dev/null; then
    # Every step below is tolerated, like the rest of this section: they need the user's
    # systemd session and the network (the large model is a ~1.6G download), and a failure
    # here used to abort the installer before Claude Code, gopls, the iGPU pin and the
    # memory setup had run.
    systemctl --user enable --now voxtype.service || \
        echo "WARN: could not enable voxtype.service now. Retry after login: systemctl --user enable --now voxtype.service"

    # Whisper models. The config is versioned in dotconfig/voxtype (linked in section 9)
    # and uses two: 'base' for everyday dictation (small, multilingual, kept loaded) and
    # 'large-v3-turbo' for meetings (swapped in by bin_configs/voxtype-meeting, because
    # this build ignores a per-run --model). 'setup --download' is idempotent, so it only
    # fetches what is missing. There is NO config edit here on purpose: the model is
    # already 'base' in the repo, and a sed would rewrite the repo through the symlink.
    for modelo in base large-v3-turbo; do
        voxtype setup --download --model "$modelo" --no-post-install || \
            echo "WARN: could not download the '$modelo' model. Retry with: voxtype setup --download --model $modelo --no-post-install"
    done

    # Quickshell OSD tree (meeting panel + engine picker). NOT versioned: voxtype copies
    # these QML files from /usr/share/voxtype/quickshell into the user's data dir, so a
    # fresh machine needs this step or the panel has nothing to render.
    voxtype setup quickshell || \
        echo "WARN: could not install the Quickshell OSD tree; the meeting panel may not open."

    systemctl --user restart voxtype.service || true
fi

# ==========================================
# 13. CLAUDE CODE
# ==========================================
# Instalador oficial de Anthropic; deja el binario en ~/.local/bin/claude (ya incluido en el PATH del zshrc).
# No viene de pacman ni de AUR, por eso va aparte y al final. curl ya se instaló en la sección 1.
# El error se tolera (igual que con AUR) para que un fallo de red aquí no aborte la instalación completa.
# The subshell with pipefail matters: without it the pipeline's status is bash's, and bash
# given an empty script (curl failed) exits 0, so a network failure was reported as installed.
echo "-> Instalando Claude Code..."
if command -v claude &>/dev/null; then
    echo "-> Claude Code ya está instalado; se omite."
elif ( set -o pipefail; curl -fsSL https://claude.ai/install.sh | bash ); then
    echo "-> Claude Code instalado. Ejecuta 'claude' tras reiniciar la shell para iniciar sesión."
else
    echo "AVISO: falló la instalación de Claude Code. Reintenta luego con: curl -fsSL https://claude.ai/install.sh | bash"
fi

# ==========================================
# 14. GOPLS (LSP DE GO)
# ==========================================
# El LSP de Go NO lo instala Mason: su handler está deshabilitado a propósito en
# dotconfig/nvim/lua/plugins/init.lua ('gopls = function() end'), así que hay que
# ponerlo a mano. 'go install' lo deja en ~/go/bin, que zshrc.local agrega al PATH.
#
# Va al final y con el error tolerado, igual que AUR y Claude Code: descarga de la
# red y un fallo acá no debe abortar una instalación que ya está completa.
#
# El guard mira la RUTA y no 'command -v gopls': en este punto del script la shell
# todavía no cargó el zshrc nuevo, así que ~/go/bin aún no está en el PATH y un
# 'command -v' fallaría siempre, reinstalando gopls en cada corrida.
#
# El debugger (delve/dlv) no va acá: viene de pacman en la sección 5.
echo "-> Instalando gopls (LSP de Go)..."
if [[ -x "$HOME/go/bin/gopls" ]]; then
    echo "-> gopls ya está instalado; se omite."
elif go install golang.org/x/tools/gopls@latest; then
    echo "-> gopls instalado en ~/go/bin/gopls."
else
    echo "AVISO: falló la instalación de gopls. Reintenta luego con: go install golang.org/x/tools/gopls@latest"
fi

# ==========================================
# 15. DRIVER DE LA iGPU, MEMORIA (ZSWAP), MONITOREO Y FIRMWARE
# ==========================================
# Va al final porque el archivo de cmdline viene del repo clonado en la sección 8, y
# porque 'gpumemwatch' necesita el symlink que crea la sección 9.
echo "-> Configurando el driver de la iGPU, la memoria y el monitoreo de GPU..."

# --- iGPU driver -------------------------------------------------------------
# Applies the answer given at the start of this script (see "iGPU driver: the one
# question this script asks", near the top). The work is in scripts/apply-igpu-driver.sh
# so the driver can be switched later without rerunning the installer:
#   bash ~/config_files/scripts/apply-igpu-driver.sh status|ask|xe|i915|default
#
# The script writes /etc/cmdline.d/xe-graphics.conf from the template in the repo plus a
# flags line for this machine's device ID. It is a COPY and not a link, for the same
# reason as power-profile-sync in section 10: mkinitcpio reads it as root while building
# the UKI, and it must not depend on /home being mounted or live in a user-writable path.
#
# APPLY_IGPU_SKIP_UKI=1 leaves the rebuild to the single 'mkinitcpio -P' further down.
# The error is tolerated: a failure here must not abort an otherwise finished install.
if [ -n "$igpu_driver" ]; then
    if APPLY_IGPU_SKIP_UKI=1 bash "$HOME/config_files/scripts/apply-igpu-driver.sh" "$igpu_driver"; then
        echo "-> iGPU driver setting written. It takes effect on the next boot."
    else
        echo "WARNING: scripts/apply-igpu-driver.sh failed; the iGPU driver was left as it was."
        echo "         Retry later with: bash ~/config_files/scripts/apply-igpu-driver.sh $igpu_driver"
    fi
else
    echo "-> No Intel GPU with a choice of driver here; the kernel default is left alone."
fi

# --- Memory: zswap, swapfiles and VM tuning ----------------------------------
# History: this section used to install a zram device in front of the SSD swapfile. That
# layout filled zram with the oldest pages and sent the live working set to the SSD (on
# 2026-12-28, 50-78% of swap-ins were coming from the disk). It was replaced by zswap,
# which keeps its pool LRU-ordered and writes only the cold tail to disk. The measurements
# are in etc/systemd/zram-generator.conf.
#
# All the steps live in scripts/apply-zswap.sh so that an already-installed machine can
# run the same thing without rerunning this installer:
#   - makes the swapfiles add up to 1.5x RAM (max 32G), in /etc/fstab: on a fresh machine one
#     /swap/swapfile of the full size (creating /swap if needed); on a machine that
#     already has a smaller one, a /swap/swapfile2 with the difference
#   - installs the section-less zram-generator.conf (no zram device)
#   - removes 'zswap.enabled=0' from /etc/kernel/cmdline, installs /etc/cmdline.d/zswap.conf
#   - installs /etc/sysctl.d/90-vm-memory.conf and reloads sysctl
#   - does NOT rebuild the UKI when called from here: APPLY_ZSWAP_SKIP_UKI=1 leaves that
#     to the single 'mkinitcpio -P' right below, which embeds this change and the iGPU
#     one together. (Run standalone, the script rebuilds it itself.)
#
# The files are COPIED, not linked, for the same reason as power-profile-sync: root reads
# them at boot, before /home (the btrfs @home subvolume) is mounted.
#
# Nothing here is specific to this laptop: sizes are derived from the RAM the script
# finds, so the same call reproduces the layout on any other machine.
#
# The error is tolerated on purpose: the script stops if the disk is short on space, and
# with set -e that would abort an otherwise finished install.
echo "-> Setting up zswap, the swapfiles and the VM tuning..."
if APPLY_ZSWAP_SKIP_UKI=1 bash "$HOME/config_files/scripts/apply-zswap.sh" apply; then
    echo "-> Memory setup done. It takes effect on the next boot."
else
    echo "WARNING: scripts/apply-zswap.sh failed; the swap layout was left as it was."
    echo "         Retry later with: bash ~/config_files/scripts/apply-zswap.sh"
fi

# A hand-made /etc/sysctl.d/99-swappiness.conf (vm.swappiness=10) once shadowed the repo
# value, because 99- is read after 90-. The repo is the only source now; a stray copy is
# moved aside rather than deleted, the same policy as every other file this script
# replaces.
if [ -f /etc/sysctl.d/99-swappiness.conf ]; then
    sudo mv /etc/sysctl.d/99-swappiness.conf \
        "/etc/sysctl.d/99-swappiness.conf.bak.$(date +%Y%m%d%H%M%S)"
    sudo sysctl --system > /dev/null 2>&1 || true
    echo "-> stray /etc/sysctl.d/99-swappiness.conf moved aside (it overrode the repo value)."
fi

# earlyoom: kills one runaway process before the machine stalls on memory. The
# reasoning and thresholds are in etc/default/earlyoom.
if bash "$HOME/config_files/scripts/apply-earlyoom.sh" apply; then
    echo "-> earlyoom installed and running."
else
    echo "WARNING: scripts/apply-earlyoom.sh failed; no out-of-memory guard is active."
    echo "         Retry later with: bash ~/config_files/scripts/apply-earlyoom.sh"
fi

# systemd 263 fails three TPM units on every boot when the initramfs is the
# BusyBox one (hooks "base udev"), as it is here. The cause and the way back are
# in scripts/fix-tpm-nvpcr-units.sh.
if grep -qE '^HOOKS=.*[( ]udev[ )]' /etc/mkinitcpio.conf; then
    bash "$HOME/config_files/scripts/fix-tpm-nvpcr-units.sh" apply ||
        echo "WARNING: could not mask the failing TPM units; they only add noise at boot."
fi

# --- UKI -----------------------------------------------------------------------
# One rebuild for both cmdline changes above (the iGPU pin and zswap).
#
# La UKI lleva el cmdline embebido, así que el archivo de arriba no tiene ningún efecto
# hasta regenerarla. Sin esto el driver recién queda fijado tras la próxima actualización
# de kernel, que es justo el tipo de sorpresa diferida que conviene evitar.
#
# El error se tolera a propósito: 'mkinitcpio -P' puede fallar por /boot con poco espacio
# o por un preset ajeno, y con set -e eso abortaría una instalación ya completa. El
# sistema arranca igual con la UKI vieja; sólo no quedan aplicados el driver ni zswap.
echo "-> Regenerando la UKI para embeber el cmdline nuevo..."
if sudo mkinitcpio -P; then
    echo "-> UKI regenerada. El driver de la iGPU y zswap quedan aplicados en el próximo boot."
else
    echo "AVISO: falló 'mkinitcpio -P'. El sistema arranca con la UKI anterior."
    echo "       Reintenta luego con: sudo mkinitcpio -P"
fi

# --- Monitoreo de la GPU -----------------------------------------------------
# 'gpumemwatch' ya quedó enlazado en /usr/local/bin por la sección 9 (vive en
# bin_configs/). Acá sólo se levanta su timer de usuario, que muestrea cada 5 min a
# ~/.local/share/gpumemwatch/metrics.csv. Es lo que alimenta 'gpumemwatch report',
# el comando con el que se compara i915 contra xe antes de tocar el driver.
#
# El linger es imprescindible y es fácil de olvidar: sin él systemd mata las units de
# usuario al cerrar sesión, así que el timer dejaría huecos en la serie justo cuando la
# máquina está sin sesión abierta.
sudo loginctl enable-linger "$USER"

# Error tolerado: si el timer no arranca, se pierden métricas pero no la instalación.
if command -v gpumemwatch > /dev/null && gpumemwatch install; then
    echo "-> Timer de gpumemwatch activo. Ver estado con: gpumemwatch status"
else
    echo "AVISO: no se pudo activar el timer de gpumemwatch."
    echo "       Reintenta luego con: gpumemwatch install"
fi

# --- Firmware / BIOS ---------------------------------------------------------
# Sólo INFORMA, no flashea. Actualizar la BIOS a mitad de una instalación desatendida
# puede pedir reboot en el peor momento y es difícil de revertir, así que la decisión
# queda para vos. Importa acá porque varios bugs de la iGPU Meteor Lake se mitigan con
# PCODE nuevo, que llega justamente por BIOS.
#
# El 'refresh' va explícito además del fwupd-refresh.timer de la sección 7: el timer
# recién dispara más tarde, y sin metadatos 'get-updates' no reporta nada.
echo "-> Buscando actualizaciones de firmware (sólo informa, no las aplica)..."
if sudo fwupdmgr refresh --force > /dev/null 2>&1 && sudo fwupdmgr get-updates; then
    echo "-> Hay firmware pendiente. Aplicalo cuando quieras con: sudo fwupdmgr update"
else
    echo "-> Sin actualizaciones de firmware pendientes (o sin red / equipo no soportado)."
fi

echo "---"

# ==========================================
# 16. DESHABILITAR XFCONF (arrastre de Thunar)
# ==========================================
# Thunar trae libxfce4ui → xfconf, que levanta xfconfd. En un entorno Hyprland
# ese daemon ES EL ÚNICO que registra los atajos de teclado de XFCE, y como
# 'Print' / 'Shift+Print' / 'Alt+Print' quedan bindeados a xfce4-screenshooter,
# roban la tecla antes de que hyprshot (el tool correcto en Wayland) la vea.
# xfce4-screenshooter captura a través de XWayland; a scale >1 el buffer es
# menor y la captura sale borrosa.
#
# Thunar funciona perfectamente sin xfconfd: sólo pierde la persistencia de
# ajustes de UI (tamaño del side pane, posición del toolbar), que en una
# instalación fresca no hay nada que recordar.
#
# Se detiene el servicio y se enmascara para que no arranque de nuevo.
# Es idempotente: si xfconfd no está corriendo o ya está enmascarado, no falla.
echo "-> Deshabilitando xfconfd (no necesario en Hyprland, causa capturas borrosas)..."
if systemctl --user is-active --quiet xfconfd.service 2>/dev/null; then
    systemctl --user stop xfconfd.service
fi
if ! systemctl --user is-enabled --quiet xfconfd.service 2>/dev/null; then
    # Ya estaba detenido o no existe; enmascarar de todas formas para que
    # thunar no lo levante de nuevo por D-Bus.
    systemctl --user mask xfconfd.service 2>/dev/null || true
else
    systemctl --user mask xfconfd.service
fi
# Limpieza de los bindeos ya existentes en xfconf (si los hay).
# Los tres son idempotentes: si la clave no existe, el '-r' falla en silencio.
if command -v xfconf-query &>/dev/null; then
    xfconf-query -c xfce4-keyboard-shortcuts -p "/commands/default/Print" -r 2>/dev/null || true
    xfconf-query -c xfce4-keyboard-shortcuts -p "/commands/default/<Shift>Print" -r 2>/dev/null || true
    xfconf-query -c xfce4-keyboard-shortcuts -p "/commands/default/<Alt>Print" -r 2>/dev/null || true
fi
echo "-> xfconfd deshabilitado. Thunar sigue funcionando; los atajos de Print los maneja hyprshot."

echo "---"
echo "=== ¡Instalación completada con éxito! ==="
echo "Tu sistema cuenta con yay instalado y listo para usar."
echo "Reinicia el equipo: ly te mostrará la pantalla de login y ahí seleccionas la sesión de Hyprland."
echo "(También puedes iniciarlo sin reiniciar ejecutando: Hyprland)"

exit 0

# ==============================================================================
#                 GUÍA DE CONFIGURACIÓN POST-INSTALACIÓN
# ==============================================================================
#
# Notes on how the pieces this script installs fit together. Nothing here has to be
# built by hand: the configuration is versioned under ~/config_files/dotconfig and
# section 9 links it into ~/.config. This is a map of where each thing lives and what
# to edit when you want to change it.
#
# ------------------------------------------------------------------------------
# 1. ATAJOS MULTIMEDIA (ya configurados en dotconfig/hypr/hyprland.lua)
# ------------------------------------------------------------------------------
# Volumen y micrófono con wpctl (WirePlumber), brillo con brightnessctl y control de
# reproducción con playerctl — todo mapeado a las teclas XF86 en hyprland.lua.
# pamixer queda instalado como alternativa por línea de comandos: pamixer -i 5 / -d 5 / -t
#
# ------------------------------------------------------------------------------
# 2. CAPTURAS DE PANTALLA (ya configuradas en hyprland.lua)
# ------------------------------------------------------------------------------
# La tecla Print captura una región con hyprshot y la abre en satty para anotar/guardar.
# grim y slurp quedan instalados como alternativa de bajo nivel:
#   grim -g "$(slurp)" - | wl-copy      # región directa al portapapeles
#
# ------------------------------------------------------------------------------
# 3. AUTOSTART (already configured in dotconfig/hypr/hyprland.lua)
# ------------------------------------------------------------------------------
# The hl.on("hyprland.start") block starts, in this order: the voxtype dictation daemon
# (after importing the session environment into systemd), the GTK dark-theme settings,
# the terminal, hyprpaper, ~/.config/waybar/auto-reload.sh, hypridle, mako, the Quickshell
# visors ('qs -n -c visors -d'), the polkit-gnome agent, the cliphist watcher and the
# desktop keyring.
#
# Waybar has no line of its own on purpose: auto-reload.sh launches the bar AND watches
# its config. Adding a separate 'waybar' would put two bars on screen.
#
# A new daemon goes in that block:   hl.exec_cmd("my-daemon")
#
# ------------------------------------------------------------------------------
# 4. APPLICATION LAUNCHER (dotconfig/hypr/hyprland.lua and dotconfig/rofi)
# ------------------------------------------------------------------------------
# The Hyprland config is Lua, not hyprland.conf: the old 'bind = $mainMod, space, exec, ...'
# syntax does not apply. The launcher binds are already there:
#
#   local launcher = "rofi -show drun -show-icons"
#   local runner   = "rofi -show run"
#   hl.bind(mainMod .. " + Space", hl.dsp.exec_cmd(launcher))     -- SUPER + SPACE: apps
#   hl.bind(secondMod .. " + Space", hl.dsp.exec_cmd(runner))     -- SUPER + SHIFT + SPACE: commands
#
# The same family has SUPER + CONTROL + SPACE (find-file) and SUPER + ALT + SPACE
# (recent-files). The full list of binds is in docs/hyprland/README.md (SUPER + A shows it).
#
# rofi's look is versioned too: dotconfig/rofi/config.rasi loads dark.rasi as its theme.
# Section 9 links the directory into ~/.config/rofi, so there is nothing to generate with
# 'rofi -dump-config'; edit those two files.
#
# ------------------------------------------------------------------------------
# 5. IDLE AND LOCK (dotconfig/hypr/hypridle.conf and dotconfig/hypr/profiles)
# ------------------------------------------------------------------------------
# hypridle.conf is already written and linked. Its timeouts are variables, and the values
# come from a profile:
#
#   $WARN     dim the screen (1 minute before locking)
#   $LOCK     lock with hyprlock, through 'loginctl lock-session'
#   $DPMS     turn the display off, always 30 s after $LOCK
#   $SUSPEND  suspend, only when running on battery
#
#   profiles/office.conf   lock at 5 min, suspend at 10   (the default section 9 sets)
#   profiles/home.conf     lock at 10 min, suspend at 15
#   profiles/active.conf   symlink to the one in use; machine state, not versioned
#
# Switch with:  hypridle-profile home      /      hypridle-profile office
# To change a time, edit the profile, not hypridle.conf.
#
# One trap if you add a listener that touches the display: with the Lua config,
# 'hyprctl dispatch dpms off' does NOT work (it is parsed as Lua code). The form is
#
#   hyprctl dispatch 'hl.dsp.dpms({ action = "off" })'
#
# and the field is 'action', not 'state': an unknown key makes the dispatcher TOGGLE, so
# it can turn the display off when you meant on. Both mistakes exit 0 and say nothing.
# The full explanation is in hypridle.conf.
#
# ------------------------------------------------------------------------------
# 6. THE BAR (dotconfig/waybar, linked into ~/.config/waybar)
# ------------------------------------------------------------------------------
# Already configured. The files that matter:
#   config.jsonc     structure: which modules sit left, centre and right
#   style.css        colours, borders and spacing, in plain CSS
#   scripts/         the helpers behind the custom modules (swap, disk, keyboard layout, submap)
#   auto-reload.sh   starts the bar and restarts it when one of the files above is saved
#
# Icons come from the fonts section 6 installs (Font Awesome, Symbols Nerd Font). If a
# module shows an empty box instead of an icon, the font is what is missing.
#
# ------------------------------------------------------------------------------
# 7. TEMAS OSCUROS Y ESTÉTICA GTK (lxappearance)
# ------------------------------------------------------------------------------
# Dado que no tienes un entorno de escritorio completo (como GNOME o KDE) que maneje
# las preferencias visuales de las aplicaciones, ejecuta 'lxappearance' desde tu terminal
# o rofi. Te permitirá seleccionar de forma global el tema oscuro, cursores y paquetes
# de iconos (como Papirus) para que aplicaciones como Firefox y Thunar no se vean blancas
# o con estilos viejos.
#
# ------------------------------------------------------------------------------
# 8. PERFILES DE ENERGÍA (ya configurados en la sección 10)
# ------------------------------------------------------------------------------
# /usr/local/bin/power-profile-sync sets the profile from the charger state
# (/sys/class/power_supply/A*/online). Both states use 'balanced' today: on the
# T14 Gen 5 'performance' measured no faster and ran hotter at idle.
#
# On another machine, measure before deciding:
#   bash ~/config_files/scripts/bench-power-profiles.sh
# and, if 'performance' is clearly faster there, override it for that machine
# only (the file is not in the repo):
#   echo 'AC_PROFILE=performance' | sudo tee /etc/default/power-profile-sync
#   sudo systemctl start power-profile-sync.service
#
# Para ver el estado y cambiarlo a mano:
#   powerprofilesctl get / list / set balanced
#   systemctl start power-profile-sync.service   # vuelve a sincronizar con el cargador
#
# Un cambio manual (por ejemplo con el click en el módulo de Waybar) dura hasta el
# próximo evento de cargador, boot o resume; ahí se resincroniza.
#
# To change the default for every machine, edit AC_PROFILE / BATTERY_PROFILE in
# bin_configs/power-profile-sync and run section 10 again.
#
# Sustained power cap (not applied by this script, the value is per machine):
# if long builds sit at 100 C, the firmware allows more sustained power than
# the cooling removes. Measure, then keep the fastest cap:
#   sudo bash ~/config_files/scripts/bench-power-caps.sh
#   bash ~/config_files/scripts/apply-power-cap.sh apply 20   # T14 Gen 5 value
# With a cap in place, 'performance' on AC is worth it: the firmware lets the
# fan spin faster in that profile (about 4300 against 3770 rpm on the T14) and
# the cap keeps out the extra watts that made it run hot. Same override file:
#   echo 'AC_PROFILE=performance' | sudo tee /etc/default/power-profile-sync
#
# ------------------------------------------------------------------------------
# 9. DRIVER DE LA iGPU: i915 vs xe (configurado en la sección 15)
# ------------------------------------------------------------------------------
# La iGPU es una Intel Meteor Lake-P (8086:7d45). Dos drivers del kernel la soportan,
# i915 (el viejo) y xe (el nuevo), y en kernel 7.x LOS DOS reclaman el device: xe gana
# por defecto. /etc/cmdline.d/xe-graphics.conf fija esa elección explícitamente para que
# una actualización de kernel no la invierta en silencio.
#
# The installer asks which one at the start (default: xe, or whatever is already pinned).
# To see or change it afterwards, use the script rather than editing /etc by hand; it
# writes the flags for this machine's device ID and rebuilds the UKI:
#
#   bash ~/config_files/scripts/apply-igpu-driver.sh status
#   bash ~/config_files/scripts/apply-igpu-driver.sh xe        # or: i915, default, ask
#
# LA TRAMPA, si alguna vez lo tocás a mano: para cambiar de driver hay que INVERTIR las
# banderas del archivo, NO borrarlo. Borrarlo sólo quita la fijación y vuelve al default
# del kernel. Y la UKI lleva el cmdline embebido: sin 'mkinitcpio -P' editar el archivo
# no tiene ningún efecto. Verificá el resultado en vez de asumirlo:
#
#   cat /proc/cmdline
#   lspci -nnk -s 00:02.0        # la línea "Kernel driver in use" es la que manda
#
# EL BUG CONOCIDO de xe acá son los 'TLB invalidation fence timeout' que pegan la
# pantalla ~1 segundo (visibles con 'journalctl -k | grep TLB'). El driver le pide al
# GuC invalidar la TLB, el GuC no contesta, y a los HZ/4 = 250ms + latencia de la cola
# CTB el driver firma la fence con -ETIME y libera al compositor. NO hay reset de GPU:
# por eso no hay corrupción ni se cae la sesión. Frecuencia medida: ~0.23/hora.
#
# NO es obvio que i915 sea mejor: la variante del mismo bug en i915 es PEOR (cuelgue
# duro tras resume de s2idle, pantalla negra con el kernel vivo). Upstream no lo arregló;
# los parches viven en el árbol de Intel. Antes de cambiar el driver, mirá los datos:
#
#   gpumemwatch report           # compara las eras de cada driver (memoria, errores, térmica)
#   intel_gpu_top                # ocupación de los engines, para correlacionar pegones
#
# Otra vía de mitigación es firmware: parte de estos bugs se arreglan con PCODE nuevo
# que llega por BIOS. La sección 15 avisa si hay algo pendiente; aplicarlo es manual:
#
#   sudo fwupdmgr refresh && sudo fwupdmgr update
#
# ------------------------------------------------------------------------------
# 10. IMPRESIÓN WIFI (paquetes en la sección 5, servicios en la sección 7)
# ------------------------------------------------------------------------------
# Para añadir la impresora: ejecutá 'system-config-printer' y entrá en "Añadir".
# Debería aparecer sola bajo "Impresoras de red". La otra vía es http://localhost:631.
#
# NO se instala ningún driver a propósito: cualquier impresora de los últimos años
# soporta IPP Everywhere / AirPrint, o sea que CUPS habla con ella sin driver. Sólo
# si la tuya es vieja o imprime mal hace falta uno, y depende de la marca:
#   HP      -> hplip                          (repos oficiales)
#   Epson   -> epson-inkjet-printer-escpr     (repos oficiales)
#   Brother -> yay -S brother-<modelo>        (AUR, buscá tu modelo exacto)
#   Canon / genéricas -> gutenprint + foomatic-db
#
# El usuario NO necesita estar en ningún grupo extra: cups-files.conf de Arch trae
# 'SystemGroup sys root wheel' y este usuario ya está en wheel (sale del instalador
# de Arch). El grupo 'lp' sólo hace falta para impresoras USB conectadas directo.
#
# Diagnóstico cuando la impresora no aparece:
#   avahi-browse -rt _ipp._tcp          # ¿la ve la red? Si sale vacío, es avahi/firewall
#   systemctl status avahi-daemon cups  # ¿están corriendo los dos?
#   sudo ufw status | grep 5353         # ¿está la regla de mDNS?
#   resolvectl mdns                     # debe decir 'no' en todos lados (lo apaga la sección 7)
#   lpstat -p -d                        # impresoras ya configuradas y cuál es la predeterminada
#
# Documentación ampliada: docs/linux/impresion.md
#

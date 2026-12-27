# Everything Kite needs for everyday use

Written down December 14, 2026, for later. The order of work is in [plan.md](plan.md).
From three places: the owner's goals, a usability review written by ChatGPT from Kite's
documentation, and Claude's ideas from working on the code.

**(part)** = something of it exists and needs finishing.

## The owner's goals

- A whole operating system, not a lot of parts. Usable, not one more feature.
- Installation first.
- Flatpak apps and Windows apps, installed and really used.
- Customizing as a full library, not a few settings.

## Ready for everybody when a person can

1. Download Kite and install it on their computer.
2. Connect to Wi-Fi without commands.
3. Watch YouTube and browse modern websites.
4. Download and install apps.
5. Write documents and manage files.
6. Play music and make voice calls.
7. Connect external devices.
8. Update safely.
9. Recover from common failures.
10. Use it for a whole week without another system.

## The list (from the review)

### 1. Installation and first start (critical)
- [ ] Install on real computers; start from a USB stick (part: works in QEMU)
- [ ] Beside Windows or Linux, without erasing the disk; a partition editor
- [ ] Secure Boot
- [ ] Finding hardware and setting up its drivers by itself
- [ ] Language, time zone, keyboard layout; the first user; a welcome app
- [ ] Recovery environment
- [ ] Live desktop without installing (part: the ISO does this)
- [ ] Minimum and recommended hardware, written down

### 2. Hardware (critical)
- [ ] USB: keyboards, mice, sticks, external disks; wireless ones
- [ ] NVMe and SATA disks
- [ ] Wi-Fi, Ethernet cards, Bluetooth
- [ ] Headphones, speakers, microphones, webcams, printers
- [ ] Touchpads, touchscreens, game controllers
- [ ] More than one monitor; HDMI and DisplayPort
- [ ] AMD, Intel and NVIDIA graphics

### 3. Network (critical)
- [ ] DHCP, IPv6, localhost (127.0.0.1)
- [ ] Ethernet that connects by itself
- [ ] Wi-Fi: choosing a network, remembering passwords, reconnecting
- [ ] VPN, hotspots, proxies, troubleshooting, firewall settings, file sharing

### 4. Web browser (critical)
- [ ] Firefox or Chromium, ported, rather than a whole engine for Polaris (part: Mozilla's Firefox
      ESR runs, sandboxed, with pages, tabs, mouse and keyboard; slow: details.md, "Firefox")
- [ ] JavaScript, CSS, video and audio, WebGL, WebRTC, hardware acceleration
- [ ] Tabs, bookmarks, history, passwords, downloads and uploads, extensions, cookies, private windows
- [ ] Working: YouTube, Google, Discord, GitHub, Reddit, Netflix, Gmail, ChatGPT, Wikipedia

### 5. Lumen
- [ ] Desktop icons and right-click menus; a taskbar you can change; app search; system tray
- [ ] Notifications, quick settings
- [ ] Virtual desktops, window snapping, Alt+Tab, animations, drag and drop, fullscreen apps
- [ ] Global shortcuts, screenshots, screen recording
- [ ] Themes, icon packs, lock screen choices (part: wallpaper, accent color, light and dark title bars)
- [ ] Scaling, changing the resolution while running, arranging monitors (part: set at startup)
- [ ] Accessibility: on-screen keyboard, magnifier, screen reader

### 6. Files
- [ ] Recycle bin and restoring; search; previews and thumbnails; properties; permissions
- [ ] Drag and drop; progress, pause and cancel
- [ ] Open with, default apps, hidden files
- [ ] Mounting and ejecting drives; NTFS, FAT32, exFAT, ext4; network folders
- [ ] ZIP files from the file manager (part: command-line tools)
- [ ] System files that stay changed after a restart; backups and recovery

### 7. Settings, all without a terminal
- [ ] System, display, appearance, network, Bluetooth, sound, storage, power, apps, accounts,
      privacy, security, accessibility, gaming, input, date and time, language
      (part: network, accounts, name, wallpaper, volume)

### 8. Apps
- [ ] Firefox or Chromium (critical), LibreOffice, VLC, Discord, VS Code, Steam, GIMP, OBS Studio
- [ ] Our own: PDF reader, calendar, archive manager, disk manager
      (there already: calculator, clock, pictures, system monitor)

### 9. Software
- [ ] Search, categories, screenshots, descriptions, progress
- [ ] Update everything; uninstall; recover from a failed install
- [ ] An official repository, others' repositories, signed packages, verified publishers
- [ ] Compatibility notes; installing .deb and .exe files by double-click; Flatpak

### 10. Games
- [ ] OpenGL and Vulkan on the graphics card; fullscreen; high and variable refresh rates
- [ ] Steam, Proton, Wine, DirectX translation, 32-bit games, Heroic, Minecraft
- [ ] Controllers, performance profiles, FPS overlay, recording, save management

### 11. Laptops
- [ ] Battery: level, time left, charging, warnings, shutting down when low
- [ ] Sleep, hibernation, closing the lid
- [ ] Brightness, keyboard light, function keys, touchpad gestures, tap to click
- [ ] Power modes, temperature management

### 12. Sound and calls
- [ ] Recording; choosing input and output; volume per app; media keys; surround sound
- [ ] Bluetooth and USB audio; voice and video calls; screen sharing
- [ ] Playing music and video

### 13. Updates and repair (critical)
- [ ] An updater with a window; automatic security updates; notifications
- [ ] From one release to the next without reinstalling
- [ ] Rolling back, restore points, recovering from a failed update
- [ ] Backups, factory reset, disk cleanup, repair tool, crash reports

### 14. Safety
- [ ] A password from the start; no root without one; asking before administrator actions
- [ ] App permissions; safe password and key storage; locking by itself; disk encryption
- [ ] Firewall on; signed apps and updates; protection from harmful apps and from deleting system files

### 15. Polish
- [ ] One look, the same menus and shortcuts everywhere; smooth scrolling and animations
- [ ] Clear errors, progress, confirmations, tooltips
- [ ] Time from the internet; emoji; other languages; spell checking
- [ ] Clipboard history; remembering windows and sessions; surviving app crashes
- [ ] No terminal for ordinary things

## Claude's ideas

**The big decision: whose kernel?** The items that need the most work here are drivers: Wi-Fi,
Bluetooth, graphics cards, laptops. Linux has had thousands of people on those for decades; one
person can't write them all. Three ways to go:

1. **Kite's own kernel everywhere.** Most fun and most Kite's own. Good in a virtual machine and on
   a few chosen computers. Wi-Fi, fast graphics and Steam stay far away.
2. **Lumen and Kite's apps on the Linux kernel.** Hardware, Flatpak, Wine and Steam mostly come with
   it. Kite's programs already use Linux's system calls, but the desktop would need a new way to
   reach the screen, mouse and keyboard (it uses Kite's `/dev/window`).
3. **Both:** one desktop and one set of apps; the Linux kernel for everyday computers, Kite's own
   kernel as the project it is today. *Claude would pick this one* if the goal is replacing Windows
   for ordinary people. If the goal is having built it all, pick the first.

**Other ideas**

- If staying with Kite's kernel: pick **one real computer** and support exactly that, then a second.
- Make it good in a virtual machine first. The review would start with real hardware; but the
  installer, updates, files and settings are needed either way, and they're quicker to test there.
- Small things worth a lot early: DHCP, 127.0.0.1, Alt+Tab, window snapping, a recycle bin, a
  password at the first start.
- Firefox is the best single goal after installation: what it needs (threads, fonts, sound, GTK,
  localhost, a sandbox) is what Flatpak and Wine need too.
- Every finished item gets a test, as now, and "done" means somebody did it without the terminal.
- Use Kite for half an hour each week and write down what annoys you. That list comes before this one.
- Finish one section before starting the next. This list is years of work, so it's a map, not a promise.

## The review's order, to compare

1. Real hardware: USB, NVMe, SATA, Ethernet, safe installation, storage that lasts.
2. Daily use: Wi-Fi, Firefox, sound, files, settings, security.
3. The desktop: graphics cards, GTK, Qt, XWayland, more apps.
4. Reliability: updates, recovery, laptops, office apps, calls.
5. Steam, modern games, more Windows apps, much more hardware.

Its percentages (75% basic system, 45% desktop, 10% real hardware, 5% laptops...) are guesses
from the documentation, as it says itself, not measurements.

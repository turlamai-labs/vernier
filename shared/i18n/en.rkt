#lang racket/base

;; English strings. Keys are stable identifiers; UI truth = design/prototype/.
;; Explanatory copy is a product asset, not a comment — keep it at teaching
;; quality and mirror every key in zh.rkt.

(provide strings)

(define strings
  (hasheq
   ;; ---- app ----
   'app-name "Vernier"
   'tagline "XCP calibration workbench: read it, change it, prove it"
   ;; ---- online update (phrases for api/app/update-* states) ----
   'update-idle "Updates are checked when you open the About panel."
   'update-checking "Checking for updates…"
   'update-available "Vernier ~a is available. Download it to install."
   'update-up-to-date "You are on the latest version."
   'update-downloading "Downloading Vernier ~a…"
   'update-downloaded "Vernier ~a is downloaded. Run the installer to upgrade; your calibration files are untouched."
   'update-cancelled "The update download was cancelled."
   'update-error "Updates cannot be verified right now. Check your connection and try again later; nothing was installed."
   'action-about "About Vernier…"
   'label-version "Version ~a"
   'action-check-updates "Check for updates"
   'action-download-update "Download update"
   'action-close "Close"
   'label-installer "Installer: ~a"

   ;; ---- description ----
   'section-description "ECU description"
   'label-description-file "Description file"
   'label-module "Module"
   'label-count-measurements "Measurements"
   'label-count-characteristics "Characteristics"
   'action-open-a2l "Open A2L…"
   'action-load-demo "Load demo"
   'note-no-description "No description loaded. Open an A2L file or load the demo."
   'filter-a2l "ASAM MCD-2 MC description"
   'dialog-open-a2l "Open an A2L description"

   ;; ---- ECU connection ----
   'action-connect-ecu "Connect to ECU…"
   'dialog-connect-title "Connect to an ECU"
   'dialog-connect-hint "Reads and writes go to this ECU over XCP instead of the built-in virtual ECU. The loaded description stays as it is."
   'label-transport "Transport"
   'label-host "Host"
   'label-port "Port"
   'hint-host "e.g. 192.168.1.10"
   'action-connect "Connect"
   'action-disconnect "Disconnect"
   'action-cancel "Cancel"
   'transport-virtual "Virtual ECU"
   'transport-remote "Real ECU over XCP. Reads and writes go to it."
   'phrase-connected "Connected to the ECU over ~a."
   'phrase-disconnected "Back to the built-in virtual ECU."
   'err-host-missing "Enter the host name or IP address of the ECU."
   'err-port "The port must be a whole number between 1 and 65535."

   ;; ---- pages ----
   'label-page "Page"
   'page-work "Working page"
   'page-reference "Reference page"
   'page-flash "Flash"
   'note-page-work "Edits go to the working page in RAM. The ECU uses these values immediately."
   'note-page-reference "The reference page holds the values the ECU booted with. Read-only view."
   'note-page-flash "Flash holds what survives a power cycle. Burn the working page to update it."
   'action-burn "Burn to flash"
   'action-restore "Restore from reference"
   'phrase-burned "Working page copied to flash."
   'phrase-restored "Working page restored from the reference page."
   'label-checksum "Checksum"
   'action-checksum "Verify"
   'note-checksum-none "Not verified yet."
   'note-checksum-ok "Flash matches the working page."
   'note-checksum-differs "Flash differs from the working page. Burn to persist."

   ;; ---- measurements ----
   'section-measurements "Measurements"
   'label-name "Name"
   'label-value "Value"
   'label-unit "Unit"
   'label-address "Address"
   'label-type "Type"
   'label-description "Description"
   'action-start-daq "Start measuring"
   'action-stop-daq "Stop"
   'phrase-daq-running "Measuring ~a signals every ~a ms."
   'phrase-daq-stopped "Measurement stopped."
   'note-no-measurements "No measurements in this description."
   'note-select-measurements "Tick the signals to measure, then start."
   'label-selected "~a selected"

   ;; ---- characteristics ----
   'section-characteristics "Characteristics"
   'note-select-characteristic "Select a characteristic in the navigator to edit it."
   'label-raw "Raw"
   'label-physical "Physical"
   'action-write "Write"
   'action-read "Read"
   'phrase-written "Written: ~a value(s)."
   'note-write-hint "Type a physical value. The raw value is shown next to it; tables are written in raw values."
   'note-curve-axis "Axis points"
   'label-row "~a"
   'label-col "~a"
   'err-value-count "The number of values does not match the size of this characteristic."

   ;; ---- errors ----
   'err-unknown-measurement "No measurement with this name in the loaded description."
   'err-unknown-characteristic "No characteristic with this name in the loaded description."
   'err-page-unknown "This page does not exist on the ECU."
   'err-daq-empty "Select at least one measurement to start."
   'err-file-missing "The description file does not exist."
   'err-transport-target "The ECU address must be a host name, a port number and a transport of udp or tcp."
   'err-no-virtual-ecu "The ECU is a real one connected over XCP; its flash is not readable directly."
   'err-xcp "The ECU rejected the request: ~a"))

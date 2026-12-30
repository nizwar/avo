import AvoProtocol

/// The engine's mouse: a wheel mouse on virtio-input (Description::mouse in
/// engine/hvf/vmm/src/virtio/input.rs) that avo-vmm's `mouse` command moves.
/// HostAgent plays the MOUSE records of a window with the native keyboard and
/// mouse on it (docs/protocol.md): Android then has a real mouse, which games
/// can capture for their camera.
enum EngineMouse {
    /// Its name in Android (/sys/class/input/input*/name).
    static let name = "Avo Mouse"

    /// The engine command for a movement in counts (y down), wheel notches
    /// (up and right positive) and the buttons held now, in the bits of
    /// MotionEvent.BUTTON_*.
    static func command(dx: Int = 0, dy: Int = 0, wheel: Int = 0, hwheel: Int = 0, buttons: UInt32) -> String {
        "mouse \(dx) \(dy) \(wheel) \(hwheel) \(buttons)"
    }

    /// The whole counts from `last` to `now`; 0 for values no window sends.
    static func distance(from last: Float, to now: Float) -> Int {
        let distance = (now - last).rounded()
        return distance.isFinite ? Int(min(max(distance, -32768), 32767)) : 0
    }

    /// Prints the mouse's virtio device (`virtio23`), with a driver or
    /// without one: function 1 of the PCI device whose function 0 is the
    /// gamepad (cuttlefish.rs). The touchscreens have such functions too,
    /// but always a driver, and other names.
    static let findScript = """
        for v in /sys/bus/virtio/devices/virtio*; do \
          case "$(readlink -f $v)" in *.1/virtio*) ;; *) continue ;; esac; \
          [ "$(cat $v/device)" = 0x0012 ] || continue; \
          if [ ! -e $v/driver ] || [ "$(cat $v/input/input*/name 2>/dev/null)" = \(HostAgent.quote(name)) ]; then basename $v; break; fi; \
        done
        """

    /// Android's name for where the mouse is plugged in (EVIOCGPHYS, which
    /// Linux's virtio_input makes from the device's name): what Android ties
    /// input devices to displays by.
    static func port(of device: String) -> String { "\(device)/input0" }

    /// Plugs it in, or takes it out: its virtio driver bound or unbound, like
    /// the gamepad's (EngineGamepad).
    static func attachScript(_ device: String) -> String {
        "[ -e /sys/bus/virtio/devices/\(device)/driver ] || echo \(device) > /sys/bus/virtio/drivers/virtio_input/bind"
    }

    static let detachScript = """
        for d in /sys/class/input/input*; do \
          if [ "$(cat $d/name)" = \(HostAgent.quote(name)) ]; then \
            basename $(readlink -f $d/device) > /sys/bus/virtio/drivers/virtio_input/unbind; \
          fi; \
        done
        """
}

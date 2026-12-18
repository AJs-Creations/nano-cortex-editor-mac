// The last thing a packet passes before it leaves the Mac, whatever the code above it does. It reads the bytes itself and
// lets them go only as one of the messages of `KitMessage`, all of them reads.

import Foundation

enum LastCheck {
    /// nil: the packet may go. Otherwise why it may not.
    static func refusal(_ packet: [UInt8]) -> String? { KitMessage(packet) == nil ? "this is not one of the messages the kit sends" : nil }
}

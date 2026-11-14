package insta360

// Link is the Bluetooth connection the app supplies. It only moves bytes: the
// app finds a device named with Spec().NamePrefix, connects, subscribes to
// Spec().Notify and passes every notification to the session's Deliver. It
// knows nothing else about the camera.
type Link interface {
	// Write sends one chunk (at most 20 bytes) to a characteristic.
	Write(char string, data []byte) error
	// Read reads a characteristic's value.
	Read(char string) ([]byte, error)
	// Close disconnects.
	Close() error
}

// LinkSpec is everything the app needs to find and connect to a camera.
// UUIDs are lowercase; 16-bit ones are written as four hex digits.
type LinkSpec struct {
	NamePrefix     string `json:"namePrefix"`
	Service        string `json:"service"`
	Write          string `json:"write"`
	Notify         string `json:"notify"`
	BatteryService string `json:"batteryService"`
	BatteryLevel   string `json:"batteryLevel"`
}

// Spec returns the X5's Bluetooth identifiers.
func Spec() LinkSpec {
	return LinkSpec{
		NamePrefix:     "X5 ",
		Service:        "be80",
		Write:          "be81",
		Notify:         "be82",
		BatteryService: "180f",
		BatteryLevel:   "2a19",
	}
}

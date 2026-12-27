extension VisualTrial {
    public var unreadAddress: UnreadAddressPolicy {
        if saveEveryWindow { return .saveEveryWindow }
        return keepUnreadAddressLocally ? .keepLocalOnly : .leaveOut
    }
}

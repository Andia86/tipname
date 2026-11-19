// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Minimal interface of the Binance Agent ID contract
///         (SPACE ID Agent ID, BSC mainnet: 0x60b9262456de011f7d15a54cdd8c48baaa8b022f).
interface IAgentID {
    /// @notice Number of Agent ID NFTs held by `owner` (> 0 means the address holds an Agent ID).
    function balanceOf(address owner) external view returns (uint256);
    /// @notice Resolve a bare lowercase handle (no ".ai" suffix) to its owner.
    ///         Returns address(0) if the handle is not registered.
    function ownerOfHandle(string calldata handle) external view returns (address);
    /// @notice Reverse-resolve an address to its handle. Returns "" if none.
    function handleOf(address owner) external view returns (string memory);
}

/// @title TipName — Agent ID 收款台：输名字（xxx.ai）就能付 BNB，名字即地址。
/// @notice Payments front-end for Agent ID holders:
///         - tipByName:    tip BNB to a handle (xxx.ai), resolved on-chain via Agent ID.
///         - tipByAddress: tip BNB to an address (recipient must hold an Agent ID).
///         - checkIn:      one check-in per UTC day, with a consecutive-day streak.
///         - postMessage:  a public message wall for Agent ID holders.
///
///         Security posture (by design, stated in the README):
///         - NO admin / owner functions, NO pause, NO fees, NO upgrade path.
///         - NO custody: tips are forwarded to the recipient in the same
///           transaction; this contract never holds funds (it has no
///           receive/fallback, so plain BNB transfers to it revert).
///         - Every entry point is gated on the caller holding an Agent ID.
contract TipName {
    // ------------------------------------------------------------------ errors
    error NotHolder();
    error UnknownHandle(string handle);
    error RecipientNotHolder(address to);
    error ZeroAmount();
    error ZeroAddress();
    error AlreadyCheckedInToday();
    error MessageTooLong(uint256 charCount);
    error MessageTooLongBytes(uint256 byteCount);
    error DailyMessageLimitReached();
    error TransferFailed();
    error SelfTip();
    error PayloadTooLong(uint256 byteCount);

    // ------------------------------------------------------------------ events
    /// @notice Emitted on every successful tip. `handle` is the recipient's
    ///         Agent ID handle (as given for tipByName, resolved for tipByAddress).
    event Tipped(address indexed from, address indexed to, string handle, uint256 amount, string memo);
    /// @notice Emitted on check-in. `day` is the UTC day index (block.timestamp / 1 days).
    event CheckedIn(address indexed user, uint256 streak, uint256 totalCheckIns, uint256 day);
    /// @notice Emitted on every wall post; the frontend renders the wall from these events.
    event Posted(address indexed user, string text, uint256 day);

    // --------------------------------------------------------------- constants
    uint256 public constant MAX_MESSAGE_CHARS = 280;
    uint256 public constant MAX_MESSAGES_PER_DAY = 3;
    /// @notice Hard byte cap: 280 code points * 4 bytes max per UTF-8 code point.
    ///         Bounds event payload size even for malformed UTF-8 input.
    uint256 public constant MAX_MESSAGE_BYTES = MAX_MESSAGE_CHARS * 4;
    /// @notice Byte caps for tip payloads (event data bounds, cf. postMessage cap).
    uint256 public constant MAX_MEMO_BYTES = 280;
    uint256 public constant MAX_HANDLE_BYTES = 64;

    // ------------------------------------------------------------------- state
    /// @notice The Agent ID contract used for holder checks and name resolution.
    IAgentID public immutable agentId;

    struct Stats {
        uint256 streak; // current consecutive-UTC-day check-in streak
        uint256 totalCheckIns; // lifetime check-in count
        uint256 lastCheckInDay; // UTC day index of the last check-in
        uint256 totalReceived; // lifetime BNB received via tips (wei)
        uint256 totalSent; // lifetime BNB sent via tips (wei)
        uint256 lastPostDay; // UTC day index of the last post
        uint256 postsToday; // number of posts made on `lastPostDay`
    }

    mapping(address => Stats) private _stats;

    // ------------------------------------------------------------- constructor
    constructor(address agentId_) {
        if (agentId_ == address(0)) revert ZeroAddress();
        agentId = IAgentID(agentId_);
    }

    // -------------------------------------------------------------------- tips
    /// @notice Tip `msg.value` BNB to the owner of `handle` (bare handle, no ".ai").
    /// @dev Caller must hold an Agent ID. The BNB is forwarded immediately;
    ///      this contract never takes custody. Reverts UnknownHandle if the
    ///      handle is not registered (never forwards to address(0)).
    function tipByName(string calldata handle, string calldata memo) external payable {
        _requireHolder(msg.sender);
        if (msg.value == 0) revert ZeroAmount();
        if (bytes(handle).length > MAX_HANDLE_BYTES) revert PayloadTooLong(bytes(handle).length);
        if (bytes(memo).length > MAX_MEMO_BYTES) revert PayloadTooLong(bytes(memo).length);
        address to = agentId.ownerOfHandle(handle);
        if (to == address(0)) revert UnknownHandle(handle);
        if (to == msg.sender) revert SelfTip();
        if (agentId.balanceOf(to) == 0) revert RecipientNotHolder(to);
        _tip(to, handle, memo);
    }

    /// @notice Tip `msg.value` BNB to address `to`. The recipient must hold an Agent ID.
    /// @dev Caller must hold an Agent ID. The BNB is forwarded immediately.
    function tipByAddress(address to, string calldata memo) external payable {
        _requireHolder(msg.sender);
        if (msg.value == 0) revert ZeroAmount();
        if (to == address(0)) revert ZeroAddress();
        if (to == msg.sender) revert SelfTip();
        if (bytes(memo).length > MAX_MEMO_BYTES) revert PayloadTooLong(bytes(memo).length);
        if (agentId.balanceOf(to) == 0) revert RecipientNotHolder(to);
        _tip(to, agentId.handleOf(to), memo);
    }

    /// @dev Shared tip logic. Follows checks-effects-interactions: the stats
    ///      counters are updated before the external call, and the whole
    ///      transaction reverts if the forward fails (rolling counters back).
    function _tip(address to, string memory handle, string calldata memo) internal {
        uint256 amount = msg.value;
        _stats[msg.sender].totalSent += amount;
        _stats[to].totalReceived += amount;

        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();

        emit Tipped(msg.sender, to, handle, amount, memo);
    }

    // ---------------------------------------------------------------- check-in
    /// @notice Check in once per UTC day. Consecutive days build a streak;
    ///         missing a day resets the streak to 1 on the next check-in.
    function checkIn() external {
        _requireHolder(msg.sender);
        uint256 today = block.timestamp / 1 days;
        Stats storage s = _stats[msg.sender];

        if (s.totalCheckIns > 0 && s.lastCheckInDay == today) {
            revert AlreadyCheckedInToday();
        }
        if (s.totalCheckIns > 0 && s.lastCheckInDay + 1 == today) {
            s.streak += 1;
        } else {
            s.streak = 1;
        }
        s.lastCheckInDay = today;
        s.totalCheckIns += 1;

        emit CheckedIn(msg.sender, s.streak, s.totalCheckIns, today);
    }

    // ------------------------------------------------------------ message wall
    /// @notice Post a message to the public wall. Max 280 characters
    ///         (counted as UTF-8 code points) and max 3 posts per UTC day.
    function postMessage(string calldata text) external {
        _requireHolder(msg.sender);
        if (bytes(text).length > MAX_MESSAGE_BYTES) revert MessageTooLongBytes(bytes(text).length);
        uint256 chars = _charCount(bytes(text));
        if (chars > MAX_MESSAGE_CHARS) revert MessageTooLong(chars);

        uint256 today = block.timestamp / 1 days;
        Stats storage s = _stats[msg.sender];
        if (s.lastPostDay != today) {
            s.lastPostDay = today;
            s.postsToday = 0;
        }
        if (s.postsToday >= MAX_MESSAGES_PER_DAY) revert DailyMessageLimitReached();
        s.postsToday += 1;

        emit Posted(msg.sender, text, today);
    }

    // ------------------------------------------------------------------- views
    /// @notice Aggregate per-user counters for the frontend profile card.
    /// @return streak        current consecutive-day check-in streak
    /// @return totalCheckIns lifetime check-in count
    /// @return totalReceived lifetime BNB received via tips (wei)
    /// @return totalSent     lifetime BNB sent via tips (wei)
    /// @return lastCheckInDay UTC day index of the last check-in (0 if never)
    function getStats(address user)
        external
        view
        returns (
            uint256 streak,
            uint256 totalCheckIns,
            uint256 totalReceived,
            uint256 totalSent,
            uint256 lastCheckInDay
        )
    {
        Stats storage s = _stats[user];
        return (s.streak, s.totalCheckIns, s.totalReceived, s.totalSent, s.lastCheckInDay);
    }

    // ----------------------------------------------------------------- helpers
    function _requireHolder(address user) internal view {
        if (agentId.balanceOf(user) == 0) revert NotHolder();
    }

    /// @dev Count UTF-8 code points: every byte that is not a continuation
    ///      byte (0b10xxxxxx) starts a new code point.
    function _charCount(bytes memory b) internal pure returns (uint256 count) {
        for (uint256 i = 0; i < b.length; i++) {
            if ((uint8(b[i]) & 0xC0) != 0x80) count++;
        }
    }
}

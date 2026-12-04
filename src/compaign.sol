// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title Campaign_funds - audited crowdfunding
/// @notice Donors fund a campaign. The organizer pays for things first, then asks to be reimbursed
///         with a receipt. The receipt stays off-chain and only its hash goes on-chain. An independent
///         auditor checks it, signs off, and releases the money.
///         Every action is also written to a hash-linked audit log that anyone can re-check.
contract Campaign_funds {
    // ---------- roles and campaign settings ----------
    address public auditor;
    address payable public organizer;
    string public title;
    uint256 public goal;
    uint256 public deadline;

    uint256 public totalRaised;
    uint256 public totalReleased;
    uint256 public nextRequestId;

    bool public refundsEnabled;
    uint256 public refundPool; // balance left when refunds were opened

    // ---------- payout requests ----------
    enum Status {
        Pending,
        Approved,
        Rejected,
        Paid
    }

    struct ReleaseRequest {
        address payable recipient;
        uint256 amount;
        bytes32 invoiceHash; // keccak256 of the receipt file (the file itself stays off-chain)
        string description;
        Status status;
        uint256 createdAt;
    }

    mapping(address => uint256) public donations;
    mapping(uint256 => ReleaseRequest) public requests;
    mapping(uint256 => bytes) public approvalSignatures;
    address[] public donors;

    // ---------- hash-linked audit log ("mini chain") ----------
    struct LogEntry {
        uint8 action; // 1 donate, 2 request, 3 approve, 4 reject, 5 release, 6 refund, 7 refunds opened
        address actor;
        uint256 amount;
        uint256 refId;
        uint256 timestamp;
        bytes32 prevHash;
        bytes32 hash;
    }

    LogEntry[] public auditLog;
    bytes32 public lastHash; // head of the chain, starts at 0x0 (genesis)

    // ---------- events ----------
    event Donation(address indexed donor, uint256 amount, uint256 timestamp); // donation event
    event ReleaseRequested(uint256 indexed requestId, address indexed recipient, uint256 amount);
    event RequestApproved(uint256 indexed requestId, address indexed auditor);
    event RequestRejected(uint256 indexed requestId, address indexed auditor);
    event Released(uint256 indexed requestId, address indexed recipient, uint256 amount, uint256 timestamp); // Funds sent to organizer
    event RefundsEnabled(address indexed by, uint256 pool);
    event Refunded(address indexed donor, uint256 amount);
    event LogAppended(uint256 indexed index, bytes32 hash, bytes32 prevHash);

    // ---------- modifiers ----------
    modifier approvedAuditor() {
        require(msg.sender == auditor, "Caller must be an approved auditor");
        _;
    }

    modifier onlyOrganizer() {
        require(msg.sender == organizer, "Caller must be the organizer");
        _;
    }

    bool private locked;

    modifier nonReentrant() {
        require(!locked, "Reentrant call");
        locked = true;
        _;
        locked = false;
    }

    constructor(address _auditor, address payable _recipient, string memory _title, uint256 _goal, uint256 _duration) {
        require(_auditor != address(0), "invalid address");
        require(_recipient != address(0), "invalid address");
        require(_auditor != _recipient, "auditor must be independent");
        require(_goal > 0, "goal must be > 0");
        auditor = _auditor;
        organizer = _recipient;
        title = _title;
        goal = _goal;
        deadline = block.timestamp + _duration;
    }

    // ---------- donor ----------

    function donate() public payable {
        // enable donors to send funds to compaign
        require(msg.value > 0, "Send amount greater than 0");
        require(block.timestamp < deadline, "Campaign has ended");
        if (donations[msg.sender] == 0) donors.push(msg.sender);
        donations[msg.sender] += msg.value;
        totalRaised += msg.value;
        _log(1, msg.sender, msg.value, 0);
        emit Donation(msg.sender, msg.value, block.timestamp);
    }

    /// @notice Donor claims their share of the money that was never spent, once refunds are open.
    ///         Share = what they gave / total raised * what was left when refunds opened.
    function refund() public nonReentrant {
        require(refundsEnabled, "Refunds are not open");
        uint256 given = donations[msg.sender];
        require(given > 0, "Nothing to refund");
        donations[msg.sender] = 0; // effects before interaction
        uint256 amount = (given * refundPool) / totalRaised;
        _log(6, msg.sender, amount, 0);
        (bool ok,) = payable(msg.sender).call{value: amount}("");
        require(ok, "Refund failed");
        emit Refunded(msg.sender, amount);
    }

    /// @notice Fallback so money can't get stuck. After the deadline the auditor can open refunds,
    ///         and if the goal was never reached anyone can open them.
    function enableRefunds() public {
        require(!refundsEnabled, "Refunds already open");
        require(block.timestamp >= deadline, "Campaign still running");
        require(msg.sender == auditor || totalRaised < goal, "Only the auditor can open refunds");
        refundsEnabled = true;
        refundPool = address(this).balance;
        _log(7, msg.sender, refundPool, 0);
        emit RefundsEnabled(msg.sender, refundPool);
    }

    // ---------- organizer ----------

    /// @notice request payout - organizer. The invoice itself stays off-chain; only its hash is stored.
    function requestPayout(uint256 _amount, bytes32 _invoiceHash, string memory _description)
        public
        onlyOrganizer
        returns (uint256 id)
    {
        require(!refundsEnabled, "Campaign closed for refunds");
        require(_amount > 0, "Amount must be > 0");
        require(_amount <= address(this).balance, "Not enough funds in campaign");
        require(_invoiceHash != bytes32(0), "Invoice hash required");
        id = nextRequestId++;
        requests[id] = ReleaseRequest({
            recipient: organizer,
            amount: _amount,
            invoiceHash: _invoiceHash,
            description: _description,
            status: Status.Pending,
            createdAt: block.timestamp
        });
        _log(2, msg.sender, _amount, id);
        emit ReleaseRequested(id, organizer, _amount);
    }

    // ---------- auditor ----------

    /// @notice Reimburses the organizer once the request is approved. Only the auditor can release funds.
    function releaseFunds(uint256 _id) public approvedAuditor nonReentrant {
        ReleaseRequest storage r = requests[_id];
        require(_id < nextRequestId, "No such request");
        require(r.status == Status.Approved, "Request not approved");
        require(!refundsEnabled, "Campaign closed for refunds");
        require(r.amount <= address(this).balance, "Not enough funds in campaign");
        r.status = Status.Paid; // effects before interaction, stops double payouts
        totalReleased += r.amount;
        _log(5, r.recipient, r.amount, _id);
        (bool ok,) = r.recipient.call{value: r.amount}("");
        require(ok, "Transfer failed");
        emit Released(_id, r.recipient, r.amount, block.timestamp);
    }

    /// @notice The exact message the auditor signs. It binds this contract, this chain, the request id,
    ///         the amount and the invoice hash, so a signature can't be reused anywhere else.
    function approvalDigest(uint256 _id) public view returns (bytes32) {
        ReleaseRequest storage r = requests[_id];
        return keccak256(abi.encodePacked(address(this), block.chainid, _id, r.recipient, r.amount, r.invoiceHash));
    }

    /// @notice Approve a request. The auditor also attaches an ECDSA signature over the receipt hash,
    ///         which is stored on-chain so anyone can later prove the auditor signed off on that exact receipt.
    function approveRequest(uint256 _id, bytes memory _signature) public approvedAuditor {
        require(_id < nextRequestId, "No such request");
        require(requests[_id].status == Status.Pending, "Request not pending");
        bytes32 ethSigned = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", approvalDigest(_id)));
        require(recoverSigner(ethSigned, _signature) == auditor, "Invalid auditor signature");
        requests[_id].status = Status.Approved;
        approvalSignatures[_id] = _signature;
        _log(3, auditor, requests[_id].amount, _id);
        emit RequestApproved(_id, auditor);
    }

    function rejectRequest(uint256 _id) public approvedAuditor {
        require(_id < nextRequestId, "No such request");
        require(requests[_id].status == Status.Pending, "Request not pending");
        requests[_id].status = Status.Rejected;
        _log(4, msg.sender, requests[_id].amount, _id);
        emit RequestRejected(_id, msg.sender);
    }

    // ---------- signatures ----------

    function recoverSigner(bytes32 _hash, bytes memory _sig) public pure returns (address) {
        require(_sig.length == 65, "Bad signature length");
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(_sig, 32))
            s := mload(add(_sig, 64))
            v := byte(0, mload(add(_sig, 96)))
        }
        if (v < 27) v += 27;
        require(v == 27 || v == 28, "Bad signature v");
        // reject "high s" signatures so one signature can't be flipped into a second valid one
        require(uint256(s) <= 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0, "Bad signature s");
        address signer = ecrecover(_hash, v, r, s);
        require(signer != address(0), "Bad signature");
        return signer;
    }

    // ---------- audit log ----------

    function _log(uint8 _action, address _actor, uint256 _amount, uint256 _refId) internal {
        bytes32 prev = lastHash;
        bytes32 h = keccak256(abi.encode(prev, _action, _actor, _amount, _refId, block.timestamp));
        auditLog.push(LogEntry(_action, _actor, _amount, _refId, block.timestamp, prev, h));
        lastHash = h;
        emit LogAppended(auditLog.length - 1, h, prev);
    }

    /// @notice Recomputes every link in the audit log. Returns false if any entry doesn't match.
    function verifyAuditLog() public view returns (bool) {
        bytes32 prev = bytes32(0);
        for (uint256 i = 0; i < auditLog.length; i++) {
            LogEntry storage e = auditLog[i];
            if (e.prevHash != prev) return false;
            bytes32 h = keccak256(abi.encode(prev, e.action, e.actor, e.amount, e.refId, e.timestamp));
            if (h != e.hash) return false;
            prev = h;
        }
        return prev == lastHash;
    }

    // ---------- views ----------

    function getBalance() public view returns (uint256) {
        // view campaign balance
        return address(this).balance;
    }

    function auditLogLength() public view returns (uint256) {
        return auditLog.length;
    }

    function donorCount() public view returns (uint256) {
        return donors.length;
    }

    function getRequest(uint256 _id) public view returns (ReleaseRequest memory) {
        return requests[_id];
    }
}

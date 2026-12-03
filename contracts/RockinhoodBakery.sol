// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * The Bakery's Bread and Toast, on Robinhood Chain: one ERC-1155 settled FROM the server's ledger.
 *
 * Ids match lib/bakery.ts BAKERY_TOKENS: 2 Daily Bread, 3 Fresh Bread, 4 Toast, 5 Burnt Toast, 6 Golden Toast. There
 * is no id 1: Tickets are never a token (they live in the ledger, paid for in ETH, and are spent by playing).
 *
 * FRESH BREAD TRANSFERS; EVERYTHING ELSE IS SOULBOUND. Fresh Bread is what players may trade (with an ERC-2981
 * royalty). Daily Bread, Toast, Burnt Toast and Golden Toast are earned, not bought: a transfer of any of them reverts,
 * and only `settle` moves them.
 *
 * FRESH BREAD IS IN ONE PLACE AT A TIME: the fair's ledger, or here. The ledger is what the fair spends from, so a
 * token here that ALSO counted at the fair could be sold and then spent, and the next settlement would try to burn
 * Bread the seller no longer held. So the two never overlap:
 *   - `withdraw` mints Bread a player has just taken OUT of their fair balance (one ledger row, once, by the settler);
 *   - `deposit` burns a holder's own Bread here, and the server credits it back to their fair balance (once per log).
 * Nothing else creates or destroys Fresh Bread. In particular `settle` cannot touch it, so no key the house runs can
 * ever burn Bread somebody holds in their wallet.
 *
 * SETTLE MIRRORS THE REST OF THE LEDGER, IN BATCHES, ONCE EACH, as soulbound receipts: Daily Bread, Toast, Burnt Toast
 * and Golden Toast. The contract refuses a batch past its limits:
 *   - Golden Toast minted <= GOLDEN_PER_BATCH x the batch's cooks.
 *   - everything one batch mints <= the owner's per-batch ceiling, which itself has a hard maximum.
 *   - A batch id settles once.
 * And Fresh Bread withdrawn per UTC day is capped too, so a stolen settler key is a bounded loss the owner can pause,
 * not a printing press.
 *
 * ANCHOR. Each UTC day's Merkle root of the ledger's row hashes (supabase/migrations/0022_ledger_lock.sql,
 * lib/ledger-proof.ts) is written here, once, so anyone can prove their ledger rows have not been changed since.
 *
 * METADATA lives on the site (lib/bakery-metadata.ts): `uri` is one ERC-1155 `{id}` template, and `contractURI`
 * (ERC-7572) is the collection a marketplace lists. `name` and `symbol` are for the wallets and explorers that ask.
 *
 * Self-contained (no imports), like RockinhoodMarket.sol: what is deployed is what is read here.
 */
interface IERC1155Receiver {
    function onERC1155Received(address operator, address from, uint256 id, uint256 value, bytes calldata data) external returns (bytes4);
    function onERC1155BatchReceived(address operator, address from, uint256[] calldata ids, uint256[] calldata values, bytes calldata data) external returns (bytes4);
}

contract RockinhoodBakery {
    uint256 public constant DAILY_BREAD = 2;
    uint256 public constant FRESH_BREAD = 3;
    uint256 public constant TOAST = 4;
    uint256 public constant BURNT_TOAST = 5;
    uint256 public constant GOLDEN_TOAST = 6;
    /** lib/bakery.ts COOK.GOLDEN_PER_BATCH. */
    uint256 public constant GOLDEN_PER_BATCH = 3;
    /** No setting can let one batch mint more than this, or one day withdraw more Fresh Bread. */
    uint256 public constant MAX_PER_BATCH = 1_000_000;
    uint256 public constant MAX_FRESH_PER_DAY = 1_000_000;
    /** No royalty above 10%. */
    uint96 public constant MAX_ROYALTY_BPS = 1000;
    string public constant name = 'Rockinhood Bakery';
    string public constant symbol = 'BAKERY';

    mapping(uint256 => mapping(address => uint256)) private _balances;
    mapping(address => mapping(address => bool)) private _operators;

    address public owner;
    mapping(address => bool) public isSettler;
    mapping(address => bool) public isAnchorer;
    bool public paused;
    /** The most one `settle` may mint, across every id. */
    uint256 public mintPerBatch;
    /** The most Fresh Bread `withdraw` may mint in one UTC day. */
    uint256 public freshPerDay;
    /** Fresh Bread withdrawn, by UTC day (days since 1970-01-01). */
    mapping(uint256 => uint256) public freshWithdrawnOn;
    mapping(bytes32 => bool) public settled;
    /** Ledger rows already withdrawn, by `keccak256(row id)`. */
    mapping(bytes32 => bool) public withdrawn;
    mapping(uint256 => bytes32) public dayRoot;
    address public royaltyReceiver;
    uint96 public royaltyBps;
    string private _uri;
    string private _contractURI;

    event TransferSingle(address indexed operator, address indexed from, address indexed to, uint256 id, uint256 value);
    event TransferBatch(address indexed operator, address indexed from, address indexed to, uint256[] ids, uint256[] values);
    event ApprovalForAll(address indexed account, address indexed operator, bool approved);
    event URI(string value, uint256 indexed id);
    event ContractURIUpdated();
    event Settled(bytes32 indexed batchId, uint256 rows);
    event Withdrawn(bytes32 indexed rowId, address indexed to, uint256 amount);
    event Deposited(address indexed who, uint256 amount);
    event Anchored(uint256 indexed day, bytes32 root);
    event RoleSet(string role, address indexed who, bool on);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error NotSettler();
    error NotAnchorer();
    error Paused();
    error Soulbound(uint256 id);
    error UnknownId(uint256 id);
    error AlreadySettled(bytes32 batchId);
    error AlreadyAnchored(uint256 day);
    error LengthMismatch();
    error Insufficient(address who, uint256 id);
    error TooMuchGolden();
    error TooMuch();
    error OverDailyCap(uint256 left);
    error FreshBreadMovesByWithdrawAndDeposit();
    error AlreadyWithdrawn(bytes32 rowId);
    error NotApproved();
    error Unsafe(address to);
    error BadSetting();

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor(address owner_, address royaltyReceiver_, uint96 royaltyBps_, string memory uri_, string memory contractURI_, uint256 mintPerBatch_, uint256 freshPerDay_) {
        if (royaltyBps_ > MAX_ROYALTY_BPS || mintPerBatch_ > MAX_PER_BATCH || freshPerDay_ > MAX_FRESH_PER_DAY || owner_ == address(0)) revert BadSetting();
        owner = owner_;
        royaltyReceiver = royaltyReceiver_;
        royaltyBps = royaltyBps_;
        _uri = uri_;
        _contractURI = contractURI_;
        mintPerBatch = mintPerBatch_;
        freshPerDay = freshPerDay_;
        emit OwnershipTransferred(address(0), owner_);
    }

    // ── ERC-165 ──
    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == 0x01ffc9a7 // ERC-165
            || id == 0xd9b67a26 // ERC-1155
            || id == 0x0e89341c // ERC-1155 metadata URI
            || id == 0x2a55205a; // ERC-2981
    }

    // ── ERC-1155 reads ──
    function balanceOf(address account, uint256 id) public view returns (uint256) { return _balances[id][account]; }

    function balanceOfBatch(address[] calldata accounts, uint256[] calldata ids) external view returns (uint256[] memory out) {
        if (accounts.length != ids.length) revert LengthMismatch();
        out = new uint256[](accounts.length);
        for (uint256 i = 0; i < accounts.length; i++) out[i] = _balances[ids[i]][accounts[i]];
    }

    function isApprovedForAll(address account, address operator) external view returns (bool) { return _operators[account][operator]; }

    function uri(uint256) external view returns (string memory) { return _uri; }

    function contractURI() external view returns (string memory) { return _contractURI; }

    // ── ERC-2981: on Fresh Bread, the only id that can be sold ──
    function royaltyInfo(uint256 id, uint256 salePrice) external view returns (address, uint256) {
        if (id != FRESH_BREAD) return (address(0), 0);
        return (royaltyReceiver, (salePrice * royaltyBps) / 10_000);
    }

    // ── transfers: Fresh Bread only ──
    function setApprovalForAll(address operator, bool approved) external {
        _operators[msg.sender][operator] = approved;
        emit ApprovalForAll(msg.sender, operator, approved);
    }

    function safeTransferFrom(address from, address to, uint256 id, uint256 value, bytes calldata data) external {
        if (paused) revert Paused();
        if (id != FRESH_BREAD) revert Soulbound(id);
        if (from != msg.sender && !_operators[from][msg.sender]) revert NotApproved();
        _move(from, to, id, value);
        emit TransferSingle(msg.sender, from, to, id, value);
        if (to.code.length > 0 && IERC1155Receiver(to).onERC1155Received(msg.sender, from, id, value, data) != IERC1155Receiver.onERC1155Received.selector) revert Unsafe(to);
    }

    function safeBatchTransferFrom(address from, address to, uint256[] calldata ids, uint256[] calldata values, bytes calldata data) external {
        if (paused) revert Paused();
        if (ids.length != values.length) revert LengthMismatch();
        if (from != msg.sender && !_operators[from][msg.sender]) revert NotApproved();
        for (uint256 i = 0; i < ids.length; i++) {
            if (ids[i] != FRESH_BREAD) revert Soulbound(ids[i]);
            _move(from, to, ids[i], values[i]);
        }
        emit TransferBatch(msg.sender, from, to, ids, values);
        if (to.code.length > 0 && IERC1155Receiver(to).onERC1155BatchReceived(msg.sender, from, ids, values, data) != IERC1155Receiver.onERC1155BatchReceived.selector) revert Unsafe(to);
    }

    function _move(address from, address to, uint256 id, uint256 value) private {
        if (to == address(0)) revert Unsafe(to);
        uint256 b = _balances[id][from];
        if (b < value) revert Insufficient(from, id);
        unchecked { _balances[id][from] = b - value; }
        _balances[id][to] += value;
    }

    // ── Fresh Bread between the fair and the wallet ──
    /**
     * Mint the Bread one ledger row took out of a player's fair balance. Once per row, by the settler, within the day's
     * cap. The server debits the ledger FIRST and mints after, so Bread is never in both places at once.
     */
    function withdraw(bytes32 rowId, address to, uint256 amount) external {
        if (!isSettler[msg.sender]) revert NotSettler();
        if (paused) revert Paused();
        if (withdrawn[rowId]) revert AlreadyWithdrawn(rowId);
        if (to == address(0) || amount == 0) revert Unsafe(to);
        uint256 day = block.timestamp / 1 days;
        uint256 done = freshWithdrawnOn[day];
        if (done + amount > freshPerDay) revert OverDailyCap(freshPerDay > done ? freshPerDay - done : 0);
        withdrawn[rowId] = true;
        freshWithdrawnOn[day] = done + amount;
        _balances[FRESH_BREAD][to] += amount;
        emit TransferSingle(msg.sender, address(0), to, FRESH_BREAD, amount);
        emit Withdrawn(rowId, to, amount);
    }

    /** Burn your own Fresh Bread here to spend it at the fair: the server credits it once it reads this log. */
    function deposit(uint256 amount) external {
        if (paused) revert Paused();
        if (amount == 0) revert Unsafe(msg.sender);
        uint256 b = _balances[FRESH_BREAD][msg.sender];
        if (b < amount) revert Insufficient(msg.sender, FRESH_BREAD);
        unchecked { _balances[FRESH_BREAD][msg.sender] = b - amount; }
        emit TransferSingle(msg.sender, msg.sender, address(0), FRESH_BREAD, amount);
        emit Deposited(msg.sender, amount);
    }

    // ── settlement: the soulbound receipts ──
    /**
     * Mint (positive) and burn (negative) what one batch of ledger rows says, for Daily Bread and the Toasts. `cooks` is
     * how many toaster batches the rows contain, which is what bounds the Golden Toast. Fresh Bread is refused here:
     * it moves only by `withdraw` and `deposit`.
     */
    function settle(bytes32 batchId, uint256 cooks, address[] calldata who, uint256[] calldata ids, int256[] calldata amounts) external {
        if (!isSettler[msg.sender]) revert NotSettler();
        if (paused) revert Paused();
        if (settled[batchId]) revert AlreadySettled(batchId);
        if (who.length != ids.length || ids.length != amounts.length) revert LengthMismatch();
        settled[batchId] = true;

        uint256 golden; uint256 minted;
        for (uint256 i = 0; i < ids.length; i++) {
            uint256 id = ids[i];
            if (id < DAILY_BREAD || id > GOLDEN_TOAST) revert UnknownId(id);
            if (id == FRESH_BREAD) revert FreshBreadMovesByWithdrawAndDeposit();
            int256 a = amounts[i];
            if (a > 0) {
                uint256 n = uint256(a);
                if (who[i] == address(0)) revert Unsafe(who[i]);
                _balances[id][who[i]] += n;
                emit TransferSingle(msg.sender, address(0), who[i], id, n);
                minted += n;
                if (id == GOLDEN_TOAST) golden += n;
            } else if (a < 0) {
                uint256 n = uint256(-a);
                uint256 b = _balances[id][who[i]];
                if (b < n) revert Insufficient(who[i], id);
                unchecked { _balances[id][who[i]] = b - n; }
                emit TransferSingle(msg.sender, who[i], address(0), id, n);
            }
        }
        if (golden > GOLDEN_PER_BATCH * cooks) revert TooMuchGolden();
        if (minted > mintPerBatch) revert TooMuch();
        emit Settled(batchId, ids.length);
    }

    /** One UTC day's ledger root (days since 1970-01-01), written once. */
    function anchor(uint256 day, bytes32 root) external {
        if (!isAnchorer[msg.sender]) revert NotAnchorer();
        if (dayRoot[day] != bytes32(0)) revert AlreadyAnchored(day);
        dayRoot[day] = root;
        emit Anchored(day, root);
    }

    // ── the owner ──
    function setSettler(address who, bool on) external onlyOwner { isSettler[who] = on; emit RoleSet('settler', who, on); }
    function setAnchorer(address who, bool on) external onlyOwner { isAnchorer[who] = on; emit RoleSet('anchorer', who, on); }
    function setPaused(bool on) external onlyOwner { paused = on; }
    function setMintPerBatch(uint256 n) external onlyOwner { if (n > MAX_PER_BATCH) revert BadSetting(); mintPerBatch = n; }
    function setFreshPerDay(uint256 n) external onlyOwner { if (n > MAX_FRESH_PER_DAY) revert BadSetting(); freshPerDay = n; }
    function setRoyalty(address receiver, uint96 bps) external onlyOwner { if (bps > MAX_ROYALTY_BPS) revert BadSetting(); royaltyReceiver = receiver; royaltyBps = bps; }
    function setURI(string calldata uri_) external onlyOwner { _uri = uri_; emit URI(uri_, 0); }
    function setContractURI(string calldata uri_) external onlyOwner { _contractURI = uri_; emit ContractURIUpdated(); }
    function transferOwnership(address to) external onlyOwner { if (to == address(0)) revert BadSetting(); emit OwnershipTransferred(owner, to); owner = to; }
}

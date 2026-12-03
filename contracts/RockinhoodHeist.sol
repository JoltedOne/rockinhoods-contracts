// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * THE HEIST VAULT, on Robinhood Chain: the Sherwood Park Fair's weekly heist.
 *
 * A heist is a ROUND with a fixed end time and a pool of ETH that anybody may add to while it runs (the owner funds
 * it). A player joins by BURNING Sherwood Park Fair cards into this vault: each card counts for its design's weight
 * (Common 1 ... Unique 100) and double for a 1st Edition (print #1). When the round ends, every burner claims
 * pool x their weight / everybody's weight. Pro rata, never a draw: every card burned is paid for.
 *
 * A BURN IS FOREVER. The card contract has no burn, so a burned card is a card this vault holds, and THERE IS NO
 * FUNCTION HERE THAT MOVES A CARD OUT: not for the owner, not for anybody. Read the code: no transfer of a card is
 * ever made FROM this contract.
 *
 * THE WEIGHTS ARE LOCKED BEFORE THE FIRST HEIST. The owner sets a weight per card design, then `lockWeights` freezes
 * them for the contract's whole life; no round can start before that. So nobody, the owner included, can reweight a
 * card after people have burned at the old rate. The weight is read from the CARD CONTRACT's own `printOf`, never
 * from what a caller says the card is.
 *
 * THE POOL IS PAID OUT BY CLAIMS (pull, not push): one burner's wallet refusing ETH can never block anybody else's
 * payment. A round nobody burned into can be rolled into the round that is running, by the owner, so funded ETH is
 * never stranded.
 */
interface ICards {
    function ownerOf(uint256 tokenId) external view returns (address);
    function printOf(uint256 cardId) external view returns (string memory);
    function transferFrom(address from, address to, uint256 tokenId) external;
}

contract RockinhoodHeist {
    /** Cards are ids CARD_OFFSET+1 .. CARD_OFFSET+1200; 1..1200 are sealed packs, which hold no card yet. */
    uint256 public constant CARD_OFFSET = 1200;
    uint256 public constant MAX_CARD = 2400;
    uint256 public constant FIRST_EDITION_MULT = 2;

    struct Round {
        uint64 endsAt;
        uint256 pool;
        uint256 totalWeight;
        uint256 claimed;
    }

    ICards public immutable cards;
    address public owner;
    bool public weightsLocked;
    mapping(bytes32 => uint256) public weightOf; // keccak256(design slug) => weight
    uint256 public roundCount; // rounds are 1..roundCount; the latest is the only one that can be open
    mapping(uint256 => Round) private _rounds;
    mapping(uint256 => mapping(address => uint256)) public stakeOf; // round => burner => weight
    mapping(uint256 => mapping(address => bool)) public hasClaimed;
    mapping(uint256 => uint256) public burnedIn; // card id => the round it was burned into
    bool private _burning;

    event WeightsSet(uint256 designs);
    event WeightsLocked();
    event RoundStarted(uint256 indexed round, uint64 endsAt);
    event Funded(uint256 indexed round, address indexed from, uint256 amount);
    event Burned(uint256 indexed round, address indexed burner, uint256 indexed cardId, string printKey, uint256 weight);
    event Claimed(uint256 indexed round, address indexed burner, uint256 amount);
    event RolledOver(uint256 indexed fromRound, uint256 indexed toRound, uint256 amount);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error Locked();
    error NotLocked();
    error BadSetting();
    error NoOpenRound();
    error RoundRunning();
    error RoundNotOver();
    error NotACard(uint256 tokenId);
    error NoWeight(uint256 tokenId);
    error NothingToClaim();
    error PayFailed();

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor(address owner_, address cards_) {
        if (owner_ == address(0) || cards_ == address(0)) revert BadSetting();
        owner = owner_;
        cards = ICards(cards_);
        emit OwnershipTransferred(address(0), owner_);
    }

    // ── weights: set, then locked for good ──

    function setWeights(string[] calldata slugs, uint256[] calldata weights) external onlyOwner {
        if (weightsLocked) revert Locked();
        if (slugs.length == 0 || slugs.length != weights.length) revert BadSetting();
        for (uint256 i = 0; i < slugs.length; i++) {
            if (weights[i] == 0 || weights[i] > 1_000_000) revert BadSetting();
            weightOf[keccak256(bytes(slugs[i]))] = weights[i];
        }
        emit WeightsSet(slugs.length);
    }

    function lockWeights() external onlyOwner {
        if (weightsLocked) revert Locked();
        weightsLocked = true;
        emit WeightsLocked();
    }

    // ── rounds ──

    function round(uint256 id) external view returns (uint64 endsAt, uint256 pool, uint256 totalWeight, uint256 claimed) {
        Round storage r = _rounds[id];
        return (r.endsAt, r.pool, r.totalWeight, r.claimed);
    }

    /** The round taking burns now, or 0. */
    function openRound() public view returns (uint256) {
        uint256 id = roundCount;
        return id != 0 && block.timestamp < _rounds[id].endsAt ? id : 0;
    }

    /** Start the next heist; any ETH sent with the call is its first funding. Only once the last one has ended. */
    function startRound(uint64 endsAt) external payable onlyOwner {
        if (!weightsLocked) revert NotLocked();
        if (openRound() != 0) revert RoundRunning();
        if (endsAt <= block.timestamp || endsAt > block.timestamp + 60 days) revert BadSetting();
        uint256 id = ++roundCount;
        _rounds[id].endsAt = endsAt;
        emit RoundStarted(id, endsAt);
        if (msg.value > 0) { _rounds[id].pool += msg.value; emit Funded(id, msg.sender, msg.value); }
    }

    /** Add to the running heist's pool. Anybody may. */
    function fund() public payable {
        uint256 id = openRound();
        if (id == 0) revert NoOpenRound();
        if (msg.value == 0) revert BadSetting();
        _rounds[id].pool += msg.value;
        emit Funded(id, msg.sender, msg.value);
    }

    receive() external payable { fund(); }

    /** A finished round nobody burned into: its pool moves to the heist running now, so funded ETH is never stranded. */
    function rollOver(uint256 fromRound) external onlyOwner {
        Round storage r = _rounds[fromRound];
        uint256 to = openRound();
        if (to == 0) revert NoOpenRound();
        if (fromRound == 0 || fromRound == to || block.timestamp < r.endsAt) revert RoundNotOver();
        if (r.totalWeight != 0 || r.pool == 0) revert BadSetting();
        uint256 amount = r.pool;
        r.pool = 0;
        _rounds[to].pool += amount;
        emit RolledOver(fromRound, to, amount);
    }

    // ── burning ──

    /** What a card counts for if burned now: its design's weight, doubled for a 1st Edition. 0 if it cannot be burned. */
    function weightOfCard(uint256 cardId) public view returns (uint256) {
        if (cardId <= CARD_OFFSET || cardId > MAX_CARD) return 0;
        (bytes32 slug, uint256 edition) = _parse(cards.printOf(cardId));
        uint256 w = weightOf[slug];
        return edition == 1 ? w * FIRST_EDITION_MULT : w;
    }

    /** Burn cards the caller holds into the running heist. Needs `setApprovalForAll(this, true)` on the card contract. */
    function burn(uint256[] calldata cardIds) external {
        if (cardIds.length == 0) revert BadSetting();
        _burning = true;
        for (uint256 i = 0; i < cardIds.length; i++) {
            cards.transferFrom(msg.sender, address(this), cardIds[i]);
            _credit(msg.sender, cardIds[i]);
        }
        _burning = false;
    }

    /** A card sent here with safeTransferFrom is a burn too. Anything else is refused, so it never gets stuck here. */
    function onERC721Received(address, address from, uint256 tokenId, bytes calldata) external returns (bytes4) {
        if (msg.sender != address(cards)) revert NotACard(tokenId);
        if (!_burning) _credit(from, tokenId);
        return this.onERC721Received.selector;
    }

    function _credit(address burner, uint256 cardId) private {
        uint256 id = openRound();
        if (id == 0) revert NoOpenRound();
        if (cardId <= CARD_OFFSET || cardId > MAX_CARD || cards.ownerOf(cardId) != address(this)) revert NotACard(cardId);
        string memory key = cards.printOf(cardId);
        (bytes32 slug, uint256 edition) = _parse(key);
        uint256 w = weightOf[slug];
        if (w == 0) revert NoWeight(cardId);
        if (edition == 1) w *= FIRST_EDITION_MULT;
        stakeOf[id][burner] += w;
        _rounds[id].totalWeight += w;
        burnedIn[cardId] = id;
        emit Burned(id, burner, cardId, key, w);
    }

    /** "golden-apple-4" => (keccak256("golden-apple"), 4). A key with no print number has no weight. */
    function _parse(string memory key) private pure returns (bytes32 slug, uint256 edition) {
        bytes memory b = bytes(key);
        uint256 dash = type(uint256).max;
        for (uint256 i = b.length; i > 0; i--) if (b[i - 1] == '-') { dash = i - 1; break; }
        if (dash == type(uint256).max || dash == 0 || dash + 1 == b.length) return (bytes32(0), 0);
        for (uint256 i = dash + 1; i < b.length; i++) {
            uint8 c = uint8(b[i]);
            if (c < 48 || c > 57) return (bytes32(0), 0);
            edition = edition * 10 + (c - 48);
        }
        bytes memory s = new bytes(dash);
        for (uint256 i = 0; i < dash; i++) s[i] = b[i];
        slug = keccak256(s);
    }

    // ── claims ──

    /** What `who` may claim from a finished round: pool x their weight / the round's weight. */
    function claimable(uint256 id, address who) public view returns (uint256) {
        Round storage r = _rounds[id];
        if (r.endsAt == 0 || block.timestamp < r.endsAt || r.totalWeight == 0 || hasClaimed[id][who]) return 0;
        return (r.pool * stakeOf[id][who]) / r.totalWeight;
    }

    /** Pay the caller their share of a finished heist. Once. */
    function claim(uint256 id) external {
        if (block.timestamp < _rounds[id].endsAt || _rounds[id].endsAt == 0) revert RoundNotOver();
        uint256 amount = claimable(id, msg.sender);
        if (amount == 0) revert NothingToClaim();
        hasClaimed[id][msg.sender] = true;
        _rounds[id].claimed += amount;
        (bool ok, ) = msg.sender.call{ value: amount }('');
        if (!ok) revert PayFailed();
        emit Claimed(id, msg.sender, amount);
    }

    // ── owner ──

    function transferOwnership(address to) external onlyOwner {
        if (to == address(0)) revert BadSetting();
        emit OwnershipTransferred(owner, to);
        owner = to;
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == 0x01ffc9a7 || id == 0x150b7a02; // ERC-165, ERC721TokenReceiver
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * Sherwood Park Fair cards, on Robinhood Chain: one ERC-721 holding SEALED PACKS and the CARDS that come out of them.
 *
 * OPENING BURNS THE PACK AND MINTS ITS CARD, in this same contract: pack #N becomes card #(N + 1200), owned by whoever
 * opened it. One collection, and never more than 1,200 tokens at once. It is a new token on purpose: a listing or an
 * offer made for a SEALED pack names the pack's id, and once that id is burned it can never be filled. Turning the
 * pack into its card in place would leave every such listing live on a token that is now a known (and usually common)
 * card. A metadata refresh redraws the picture but cancels nothing.
 *
 * THE CONTENTS ARE FIXED WHEN THE PACK IS MINTED, AND NOBODY CAN SEE THEM. The house mints each pack with a commitment,
 * keccak256(abi.encode(tokenId, printKey, salt)), where printKey is the card print it holds ("banana-peel-17") off the
 * secret dealt run (tools/card-run.ts) and salt is the house's. The commitment says nothing about the card, and it
 * cannot be changed after: a reveal must hash to it or it reverts. So the house cannot swap a Unique out of a pack
 * somebody is about to open, and a buyer of a sealed pack buys exactly what was sealed in it.
 *
 * OPENING IS THE HOLDER'S, REVEALING IS ANYBODY'S. Every one of these takes the PACK's id.
 *   - `open(pack)`: the holder (or an approved operator) opens it, paying their own gas. The card is minted to them at
 *     once, unrevealed, until the house reveals it.
 *   - `openFor(pack, deadline, signature, printKey, salt)`: the holder signs a free EIP-712 message and the house
 *     relays it, paying the gas, opening and revealing in one transaction. A signature only works for the wallet that
 *     holds the pack when it is used, so selling a pack voids any signature its seller left lying about.
 *   - `reveal(pack, printKey, salt)`: once a pack is open, anyone holding the preimage may reveal its card. Only the
 *     house has the salt; the contract checks the preimage, not the caller.
 * A reveal before the pack is opened is refused: a sealed pack's worth is that nobody can tell what is in it.
 *
 * THE SUPPLY IS THE RUN: 1,200 packs, never more, so 1,200 cards. `totalSupply` is the tokens that exist, and opening
 * (one burned, one minted) never changes it. Which pool a pack came from (the passport's tour pool, the wheel,
 * the reserve) is the house's discipline, held to account by the run's published commitment.
 *
 * Metadata is the site's (app/metadata/cards/[id]): `tokenURI` is the base plus the id (a pack id is the sealed pack,
 * a card id its card), and the revealed print is ALSO here, in `printOf` (by CARD id), so the site reads a card from
 * the chain and never from its database.
 *
 * Self-contained (no imports), like RockinhoodBakery.sol: what is deployed is what is read here.
 */
interface IERC721Receiver {
    function onERC721Received(address operator, address from, uint256 tokenId, bytes calldata data) external returns (bytes4);
}

interface IERC1271 {
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4);
}

contract RockinhoodCards {
    string public constant name = 'Sherwood Park Fair Cards';
    string public constant symbol = 'SPFC';
    /** lib/cards.ts allPrints().length: every print in the run, once. Pack ids are 1..MAX_SUPPLY. */
    uint256 public constant MAX_SUPPLY = 1200;
    /** Pack N's card is token N + CARD_OFFSET. */
    uint256 public constant CARD_OFFSET = 1200;
    /** No royalty above 10%. */
    uint96 public constant MAX_ROYALTY_BPS = 1000;
    bytes32 public constant OPEN_TYPEHASH = keccak256('Open(uint256 tokenId,uint256 deadline)');

    /** Tokens that exist: sealed packs plus cards. Opening burns one and mints one. */
    uint256 public totalSupply;
    /** Packs ever minted, so the next pack is packsMinted + 1. */
    uint256 public packsMinted;
    mapping(uint256 => address) private _owners;
    mapping(address => uint256) private _balances;
    mapping(uint256 => address) private _approved;
    mapping(address => mapping(address => bool)) private _operators;

    /** By PACK id: its sealed contents, keccak256(abi.encode(packId, printKey, salt)). */
    mapping(uint256 => bytes32) public commitOf;
    /** By PACK id: opened (burned, its card minted). */
    mapping(uint256 => bool) public isOpened;
    /** By CARD id: the print it is, once revealed ("" before). */
    mapping(uint256 => string) public printOf;

    address public owner;
    mapping(address => bool) public isMinter;
    address public royaltyReceiver;
    uint96 public royaltyBps;
    string private _baseURI;
    string private _contractURI;

    bytes32 private immutable _domainSeparator;
    uint256 private immutable _chainId;

    event Transfer(address indexed from, address indexed to, uint256 indexed tokenId);
    event Approval(address indexed owner, address indexed approved, uint256 indexed tokenId);
    event ApprovalForAll(address indexed owner, address indexed operator, bool approved);
    event MetadataUpdate(uint256 _tokenId);
    event BatchMetadataUpdate(uint256 _fromTokenId, uint256 _toTokenId);
    event ContractURIUpdated();
    event Opened(uint256 indexed packId, uint256 indexed cardId, address indexed by);
    event Revealed(uint256 indexed cardId, string printKey);
    event MinterSet(address indexed who, bool on);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error NotMinter();
    error NotHolder();
    error NoToken(uint256 tokenId);
    error NotAPack(uint256 tokenId);
    error SoldOut();
    error WrongFirstId(uint256 expected);
    error BadCommit();
    error AlreadyOpened(uint256 tokenId);
    error NotOpened(uint256 tokenId);
    error AlreadyRevealed(uint256 tokenId);
    error WrongContents(uint256 tokenId);
    error Expired();
    error BadSignature();
    error LengthMismatch();
    error Unsafe(address to);
    error BadSetting();

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    constructor(address owner_, address royaltyReceiver_, uint96 royaltyBps_, string memory baseURI_, string memory contractURI_) {
        if (royaltyBps_ > MAX_ROYALTY_BPS || owner_ == address(0)) revert BadSetting();
        owner = owner_;
        royaltyReceiver = royaltyReceiver_;
        royaltyBps = royaltyBps_;
        _baseURI = baseURI_;
        _contractURI = contractURI_;
        _chainId = block.chainid;
        _domainSeparator = _buildDomain();
        emit OwnershipTransferred(address(0), owner_);
    }

    // ── ERC-165 ──
    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == 0x01ffc9a7 // ERC-165
            || id == 0x80ac58cd // ERC-721
            || id == 0x5b5e139f // ERC-721 metadata
            || id == 0x2a55205a // ERC-2981
            || id == 0x49064906; // ERC-4906
    }

    // ── ERC-721 reads ──
    function balanceOf(address who) external view returns (uint256) { if (who == address(0)) revert Unsafe(who); return _balances[who]; }

    function ownerOf(uint256 tokenId) public view returns (address) {
        address o = _owners[tokenId];
        if (o == address(0)) revert NoToken(tokenId);
        return o;
    }

    function getApproved(uint256 tokenId) external view returns (address) { ownerOf(tokenId); return _approved[tokenId]; }

    function isApprovedForAll(address who, address operator) public view returns (bool) { return _operators[who][operator]; }

    function tokenURI(uint256 tokenId) external view returns (string memory) {
        ownerOf(tokenId);
        return string.concat(_baseURI, _toString(tokenId));
    }

    function contractURI() external view returns (string memory) { return _contractURI; }

    function royaltyInfo(uint256, uint256 salePrice) external view returns (address, uint256) {
        return (royaltyReceiver, (salePrice * royaltyBps) / 10_000);
    }

    // ── ERC-721 writes ──
    function approve(address to, uint256 tokenId) external {
        address o = ownerOf(tokenId);
        if (msg.sender != o && !_operators[o][msg.sender]) revert NotHolder();
        _approved[tokenId] = to;
        emit Approval(o, to, tokenId);
    }

    function setApprovalForAll(address operator, bool approved) external {
        _operators[msg.sender][operator] = approved;
        emit ApprovalForAll(msg.sender, operator, approved);
    }

    function transferFrom(address from, address to, uint256 tokenId) public {
        address o = ownerOf(tokenId);
        if (o != from) revert NotHolder();
        if (!_mayManage(msg.sender, o, tokenId)) revert NotHolder();
        if (to == address(0)) revert Unsafe(to);
        delete _approved[tokenId];
        unchecked { _balances[from] -= 1; }
        _balances[to] += 1;
        _owners[tokenId] = to;
        emit Transfer(from, to, tokenId);
    }

    function safeTransferFrom(address from, address to, uint256 tokenId) external { safeTransferFrom(from, to, tokenId, ''); }

    function safeTransferFrom(address from, address to, uint256 tokenId, bytes memory data) public {
        transferFrom(from, to, tokenId);
        if (to.code.length > 0 && IERC721Receiver(to).onERC721Received(msg.sender, from, tokenId, data) != IERC721Receiver.onERC721Received.selector) revert Unsafe(to);
    }

    function _mayManage(address who, address o, uint256 tokenId) private view returns (bool) {
        return who == o || _operators[o][who] || _approved[tokenId] == who;
    }

    // ── minting: sealed packs, by the house ──
    /**
     * One sealed pack per recipient, each with its contents' commitment. Ids run on from 1, and `firstId` must be the
     * next one: a commitment names its token id, so a batch that landed on different ids than it was sealed for would be
     * packs nobody could ever open. Refused instead.
     */
    function mint(uint256 firstId, address[] calldata to, bytes32[] calldata commits) external {
        if (!isMinter[msg.sender]) revert NotMinter();
        if (to.length != commits.length) revert LengthMismatch();
        uint256 next = packsMinted;
        if (firstId != next + 1) revert WrongFirstId(next + 1);
        if (next + to.length > MAX_SUPPLY) revert SoldOut();
        for (uint256 i = 0; i < to.length; i++) {
            if (commits[i] == bytes32(0)) revert BadCommit();
            if (to[i] == address(0)) revert Unsafe(to[i]);
            uint256 id = ++next;
            _owners[id] = to[i];
            _balances[to[i]] += 1;
            commitOf[id] = commits[i];
            emit Transfer(address(0), to[i], id);
        }
        totalSupply += to.length;
        packsMinted = next;
    }

    // ── opening: the pack is burned and its card minted to the holder ──
    function open(uint256 packId) external {
        address o = _packHolder(packId);
        if (!_mayManage(msg.sender, o, packId)) revert NotHolder();
        _open(packId, o);
    }

    /** The relayed open: the holder's signature, the house's gas, and the reveal in the same transaction. */
    function openFor(uint256 packId, uint256 deadline, bytes calldata signature, string calldata printKey, bytes32 salt) external {
        if (block.timestamp > deadline) revert Expired();
        address o = _packHolder(packId);
        if (!_validSignature(o, openDigest(packId, deadline), signature)) revert BadSignature();
        _open(packId, o);
        _reveal(packId, printKey, salt);
    }

    /** Reveal the card of an opened pack. Takes the PACK id, because the commitment was made to it. */
    function reveal(uint256 packId, string calldata printKey, bytes32 salt) external {
        _reveal(packId, printKey, salt);
    }

    function cardOf(uint256 packId) public pure returns (uint256) { return packId + CARD_OFFSET; }

    /** The holder of a sealed pack. Reverts for a card id, an opened pack or a pack never minted. */
    function _packHolder(uint256 packId) private view returns (address) {
        if (packId == 0 || packId > MAX_SUPPLY) revert NotAPack(packId);
        if (isOpened[packId]) revert AlreadyOpened(packId);
        return ownerOf(packId);
    }

    function _open(uint256 packId, address holder) private {
        isOpened[packId] = true;
        // burn the pack: every listing and offer naming it dies with it
        delete _approved[packId];
        delete _owners[packId];
        emit Transfer(holder, address(0), packId);
        // and mint its card to the same holder, so the holder's balance and the supply are unchanged
        uint256 cardId = cardOf(packId);
        _owners[cardId] = holder;
        emit Transfer(address(0), holder, cardId);
        emit Opened(packId, cardId, holder);
    }

    function _reveal(uint256 packId, string calldata printKey, bytes32 salt) private {
        if (packId == 0 || packId > MAX_SUPPLY) revert NotAPack(packId);
        if (!isOpened[packId]) revert NotOpened(packId);
        uint256 cardId = cardOf(packId);
        if (bytes(printOf[cardId]).length != 0) revert AlreadyRevealed(cardId);
        if (bytes(printKey).length == 0 || keccak256(abi.encode(packId, printKey, salt)) != commitOf[packId]) revert WrongContents(packId);
        printOf[cardId] = printKey;
        emit Revealed(cardId, printKey);
        emit MetadataUpdate(cardId);
    }

    // ── EIP-712 ──
    function DOMAIN_SEPARATOR() public view returns (bytes32) { return block.chainid == _chainId ? _domainSeparator : _buildDomain(); }

    function openDigest(uint256 tokenId, uint256 deadline) public view returns (bytes32) {
        return keccak256(abi.encodePacked('\x19\x01', DOMAIN_SEPARATOR(), keccak256(abi.encode(OPEN_TYPEHASH, tokenId, deadline))));
    }

    function _buildDomain() private view returns (bytes32) {
        return keccak256(abi.encode(
            keccak256('EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)'),
            keccak256(bytes(name)), keccak256('1'), block.chainid, address(this)
        ));
    }

    /**
     * The holder's own key first (a 65-byte signature, low s only), then a contract wallet's ERC-1271 answer — the order
     * OpenZeppelin's SignatureChecker uses. Key first matters: an EIP-7702 account is an ordinary key with code on its
     * address, and asking its delegate alone would refuse a signature its own key made. No key can sign for a plain
     * contract wallet's address, so trying the key first opens nothing for one.
     */
    function _validSignature(address signer, bytes32 digest, bytes calldata sig) private view returns (bool) {
        if (sig.length == 65) {
            bytes32 r = bytes32(sig[0:32]);
            bytes32 s = bytes32(sig[32:64]);
            uint8 v = uint8(sig[64]);
            if (v < 27) v += 27;
            if (uint256(s) <= 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) {
                address got = ecrecover(digest, v, r, s);
                if (got != address(0) && got == signer) return true;
            }
        }
        if (signer.code.length == 0) return false;
        (bool ok, bytes memory out) = signer.staticcall(abi.encodeCall(IERC1271.isValidSignature, (digest, sig)));
        return ok && out.length >= 32 && abi.decode(out, (bytes4)) == IERC1271.isValidSignature.selector;
    }

    // ── the owner ──
    function setMinter(address who, bool on) external onlyOwner { isMinter[who] = on; emit MinterSet(who, on); }
    function setRoyalty(address receiver, uint96 bps) external onlyOwner { if (bps > MAX_ROYALTY_BPS) revert BadSetting(); royaltyReceiver = receiver; royaltyBps = bps; }
    function setBaseURI(string calldata uri_) external onlyOwner { _baseURI = uri_; if (packsMinted > 0) emit BatchMetadataUpdate(1, CARD_OFFSET + packsMinted); }
    function setContractURI(string calldata uri_) external onlyOwner { _contractURI = uri_; emit ContractURIUpdated(); }
    function transferOwnership(address to) external onlyOwner { if (to == address(0)) revert BadSetting(); emit OwnershipTransferred(owner, to); owner = to; }

    function _toString(uint256 v) private pure returns (string memory) {
        if (v == 0) return '0';
        uint256 len;
        for (uint256 t = v; t != 0; t /= 10) len++;
        bytes memory b = new bytes(len);
        while (v != 0) { b[--len] = bytes1(uint8(48 + (v % 10))); v /= 10; }
        return string(b);
    }
}

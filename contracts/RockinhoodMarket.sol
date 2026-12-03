// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * Atomic secondary market for Rockinhood.
 *
 * A listing is a price the owner has authorised this contract to fill. The
 * rock stays in the seller's wallet until someone calls buy(); that one
 * transaction transfers the token, pays the seller 90%, and sends 10% to the
 * creator. There is no "pay then hope" step.
 *
 * The fee is a constant, not a setter. A fee that can be changed is a fee
 * that can be set to zero, and then it is not enforced.
 */
interface IERC721 {
    function ownerOf(uint256 tokenId) external view returns (address);
    function getApproved(uint256 tokenId) external view returns (address);
    function isApprovedForAll(address owner, address operator) external view returns (bool);
    function safeTransferFrom(address from, address to, uint256 tokenId) external;
}

contract RockinhoodMarket {
    IERC721 public immutable collection;
    address payable public immutable creator;
    uint256 public constant CREATOR_FEE_BPS = 1000;

    struct Listing {
        address seller;
        uint256 price;
    }

    mapping(uint256 => Listing) public listings;

    uint256 private locked;

    event Listed(uint256 indexed tokenId, address indexed seller, uint256 price);
    event Sold(
        uint256 indexed tokenId,
        address indexed seller,
        address indexed buyer,
        uint256 price,
        uint256 creatorFee
    );
    event Cancelled(uint256 indexed tokenId, address indexed seller);

    error NotOwner();
    error NotApproved();
    error NotListed();
    error NotSeller();
    error OwnListing();
    error WrongPrice();
    error Moved();
    error ZeroPrice();
    error Reentrancy();
    error PayFailed();

    modifier nonReentrant() {
        if (locked != 0) revert Reentrancy();
        locked = 1;
        _;
        locked = 0;
    }

    constructor(address collection_, address payable creator_) {
        collection = IERC721(collection_);
        creator = creator_;
    }

    function approved(address owner, uint256 tokenId) public view returns (bool) {
        return collection.getApproved(tokenId) == address(this)
            || collection.isApprovedForAll(owner, address(this));
    }

    function list(uint256 tokenId, uint256 price) external {
        if (price == 0) revert ZeroPrice();
        if (collection.ownerOf(tokenId) != msg.sender) revert NotOwner();
        if (!approved(msg.sender, tokenId)) revert NotApproved();
        listings[tokenId] = Listing(msg.sender, price);
        emit Listed(tokenId, msg.sender, price);
    }

    function cancel(uint256 tokenId) external {
        Listing memory item = listings[tokenId];
        if (item.seller == address(0)) revert NotListed();
        if (item.seller != msg.sender) revert NotSeller();
        delete listings[tokenId];
        emit Cancelled(tokenId, msg.sender);
    }

    function buy(uint256 tokenId) external payable nonReentrant {
        Listing memory item = listings[tokenId];
        if (item.seller == address(0)) revert NotListed();
        if (item.seller == msg.sender) revert OwnListing();
        if (msg.value != item.price) revert WrongPrice();
        if (collection.ownerOf(tokenId) != item.seller) revert Moved();
        if (!approved(item.seller, tokenId)) revert NotApproved();

        delete listings[tokenId];

        uint256 fee = (item.price * CREATOR_FEE_BPS) / 10_000;
        uint256 toSeller = item.price - fee;

        collection.safeTransferFrom(item.seller, msg.sender, tokenId);

        (bool feeOk, ) = creator.call{value: fee}("");
        if (!feeOk) revert PayFailed();
        (bool sellerOk, ) = payable(item.seller).call{value: toSeller}("");
        if (!sellerOk) revert PayFailed();

        emit Sold(tokenId, item.seller, msg.sender, item.price, fee);
    }
}

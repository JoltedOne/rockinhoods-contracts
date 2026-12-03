// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/** Test-only ERC-721 for the market tests: mint, approve, approval-for-all and safeTransferFrom, nothing else. */
contract MockERC721 {
    mapping(uint256 => address) public ownerOf;
    mapping(uint256 => address) public getApproved;
    mapping(address => mapping(address => bool)) public isApprovedForAll;

    function mint(address to, uint256 id) external { ownerOf[id] = to; }
    function approve(address to, uint256 id) external { require(ownerOf[id] == msg.sender); getApproved[id] = to; }
    function setApprovalForAll(address op, bool on) external { isApprovedForAll[msg.sender][op] = on; }
    function transferFrom(address from, address to, uint256 id) public {
        require(ownerOf[id] == from, "owner");
        require(msg.sender == from || getApproved[id] == msg.sender || isApprovedForAll[from][msg.sender], "approval");
        ownerOf[id] = to;
        getApproved[id] = address(0);
    }
    function safeTransferFrom(address from, address to, uint256 id) external { transferFrom(from, to, id); }
}

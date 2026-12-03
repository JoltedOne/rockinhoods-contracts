// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * The Bakery's payout split, on Robinhood Chain. ETH sent here is divided between fixed payees by fixed shares, and
 * paid straight out in the same transaction.
 *
 * NOBODY CAN CHANGE IT. There is no owner and no setter: the payees and their shares are set once, in the constructor,
 * and the split is the same for its whole life. A new split is a new contract. That is the point: every payee can
 * read exactly what they are owed off the chain and nobody, the deployer included, can redirect it.
 *
 * PAID ON ARRIVAL, OWED IF REFUSED. Receiving ETH pays every payee their share at once. A payee whose transfer fails
 * (a contract wallet that refuses ETH) is skipped, not allowed to block everybody else's payment; what they are owed
 * stays here and `release` pays it whenever it can. Accounting is by running totals (received = balance + released),
 * so any ETH that arrives by any route is split the same way and rounding dust is paid on a later arrival.
 */
contract RockinhoodSplit {
    uint256 public constant TOTAL_SHARES = 10_000;

    address[] private _payees;
    mapping(address => uint256) public shares;
    mapping(address => uint256) public released;
    uint256 public totalReleased;
    bool private _paying;

    event Received(address indexed from, uint256 amount);
    event Paid(address indexed to, uint256 amount);
    event PaymentFailed(address indexed to, uint256 amount);

    error BadSplit();

    constructor(address[] memory payees_, uint256[] memory shares_) {
        if (payees_.length == 0 || payees_.length != shares_.length) revert BadSplit();
        uint256 sum;
        for (uint256 i = 0; i < payees_.length; i++) {
            address p = payees_[i];
            if (p == address(0) || shares_[i] == 0 || shares[p] != 0) revert BadSplit();
            _payees.push(p);
            shares[p] = shares_[i];
            sum += shares_[i];
        }
        if (sum != TOTAL_SHARES) revert BadSplit();
    }

    receive() external payable {
        emit Received(msg.sender, msg.value);
        _payAll();
    }

    function payees() external view returns (address[] memory) { return _payees; }

    /** What `who` is owed and has not been paid yet. */
    function owed(address who) public view returns (uint256) {
        uint256 received = address(this).balance + totalReleased;
        return (received * shares[who]) / TOTAL_SHARES - released[who];
    }

    /** Pay `who` whatever they are owed. Anybody may call it; the money only ever goes to the payee. */
    function release(address who) external {
        if (shares[who] == 0) revert BadSplit();
        if (!_pay(who)) revert BadSplit();
    }

    /** Pay everybody whatever they are owed. */
    function releaseAll() external { _payAll(); }

    function _payAll() private {
        // a payee paid inside this loop that sends ETH back reaches receive() again; it is credited, not re-paid
        if (_paying) return;
        _paying = true;
        for (uint256 i = 0; i < _payees.length; i++) _pay(_payees[i]);
        _paying = false;
    }

    function _pay(address who) private returns (bool) {
        uint256 amount = owed(who);
        if (amount == 0) return true;
        released[who] += amount;
        totalReleased += amount;
        (bool ok, ) = who.call{ value: amount }('');
        if (ok) { emit Paid(who, amount); return true; }
        released[who] -= amount;
        totalReleased -= amount;
        emit PaymentFailed(who, amount);
        return false;
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ERC20YieldSplit
/// @notice Abstract ERC20 base that adds **accumulable, time-bound yield
///         programs** and **stock-split / reverse-split** events on top of
///         a standard ERC20 surface. All state-changing yield/split
///         operations are exposed as `internal` hooks (`_addYieldProgram`,
///         `_deactivateYieldProgram`, `_applySplit`, `_mint`, `_burn`),
///         leaving access control entirely to the inheriting contract.
///
/// @dev    Style mirrors OpenZeppelin: subclass and wire the internal
///         hooks to whatever permissioning model you want (Ownable,
///         AccessControl, multisig, DAO, etc.).
///
///         Storage model:
///           - balanceOf(user) = shares[user] * yieldIndex / RAY
///           - shares change only on transfer/mint/burn
///           - yieldIndex moves with active programs and discrete splits
///         All write paths are O(1) or O(programs); never O(holders).
abstract contract ERC20YieldSplit {
    // --- ERC20 metadata ---
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;

    // --- Precision ---
    uint256 internal constant RAY = 1e27;
    uint256 internal constant SECONDS_PER_YEAR = 365 days;

    // --- Share accounting ---
    mapping(address => uint256) internal _shares;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 internal _totalShares;

    // --- Yield state ---
    uint256 public yieldIndex;
    uint64 public lastAccrualTime;

    // --- Yield programs (accumulable) ---
    struct YieldProgram {
        uint64 start;
        uint64 end;            // 0 = perpetual
        uint128 ratePerSecond; // RAY-scaled
        bool active;
    }
    YieldProgram[] internal _programs;

    // --- Index history (for snapshot-style reads) ---
    struct IndexPoint { uint64 timestamp; uint192 index; }
    IndexPoint[] internal _indexHistory;

    // --- Events ---
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Accrued(uint256 newIndex, uint64 elapsed);
    event ProgramAdded(uint256 indexed id, uint64 start, uint64 end, uint128 ratePerSecond);
    event ProgramDeactivated(uint256 indexed id);
    event SplitApplied(uint256 numerator, uint256 denominator, uint256 newIndex);

    // --- Errors ---
    error InsufficientBalance();
    error InsufficientAllowance();
    error ZeroAddress();
    error BadSplit();
    error BadProgramWindow();
    error UnknownProgram();

    constructor(string memory name_, string memory symbol_) {
        name = name_;
        symbol = symbol_;
        yieldIndex = RAY;
        lastAccrualTime = uint64(block.timestamp);
        _indexHistory.push(IndexPoint(uint64(block.timestamp), uint192(RAY)));
    }

    // ---------------------------------------------------------------
    // ERC20 reads
    // ---------------------------------------------------------------

    function totalSupply() public view virtual returns (uint256) {
        return _totalShares * _currentIndex() / RAY;
    }

    function balanceOf(address account) public view virtual returns (uint256) {
        return _shares[account] * _currentIndex() / RAY;
    }

    function sharesOf(address account) external view returns (uint256) {
        return _shares[account];
    }

    function currentIndex() external view returns (uint256) {
        return _currentIndex();
    }

    function programsLength() external view returns (uint256) {
        return _programs.length;
    }

    function programs(uint256 id) external view returns (YieldProgram memory) {
        return _programs[id];
    }

    function indexHistoryLength() external view returns (uint256) {
        return _indexHistory.length;
    }

    function indexHistory(uint256 i) external view returns (IndexPoint memory) {
        return _indexHistory[i];
    }

    // ---------------------------------------------------------------
    // ERC20 writes (no permissioning)
    // ---------------------------------------------------------------

    function transfer(address to, uint256 amount) external returns (bool) {
        _accrue();
        _transferShares(msg.sender, to, _amountToShares(amount));
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < amount) revert InsufficientAllowance();
            allowance[from][msg.sender] = allowed - amount;
        }
        _accrue();
        _transferShares(from, to, _amountToShares(amount));
        emit Transfer(from, to, amount);
        return true;
    }

    /// @notice Public — anyone can poke the index forward.
    function accrue() external {
        _accrue();
    }

    // ---------------------------------------------------------------
    // Internal hooks for subclasses (OZ-style)
    // ---------------------------------------------------------------

    /// @dev Mint by token-amount. Subclass guards permissioning.
    function _mint(address to, uint256 amount) internal virtual {
        if (to == address(0)) revert ZeroAddress();
        _accrue();
        uint256 s = _amountToShares(amount);
        _shares[to] += s;
        _totalShares += s;
        emit Transfer(address(0), to, amount);
    }

    /// @dev Burn by token-amount (rounded up to avoid leaving dust).
    function _burn(address from, uint256 amount) internal virtual {
        _accrue();
        uint256 s = _amountToSharesUp(amount);
        if (_shares[from] < s) revert InsufficientBalance();
        unchecked {
            _shares[from] -= s;
            _totalShares -= s;
        }
        emit Transfer(from, address(0), amount);
    }

    /// @dev Add a yield program. Subclass guards permissioning.
    function _addYieldProgram(uint64 start, uint64 end, uint128 ratePerSecond)
        internal
        virtual
        returns (uint256 id)
    {
        if (start < block.timestamp) revert BadProgramWindow();
        if (end != 0 && end <= start) revert BadProgramWindow();
        _accrue();
        id = _programs.length;
        _programs.push(YieldProgram({
            start: start,
            end: end,
            ratePerSecond: ratePerSecond,
            active: true
        }));
        emit ProgramAdded(id, start, end, ratePerSecond);
    }

    /// @dev Cap a program at `now`. Past yield is preserved; future is zeroed.
    function _deactivateYieldProgram(uint256 id) internal virtual {
        if (id >= _programs.length) revert UnknownProgram();
        _accrue();
        YieldProgram storage p = _programs[id];
        if (!p.active) return;
        p.active = false;
        if (p.end == 0 || p.end > block.timestamp) {
            p.end = uint64(block.timestamp);
        }
        emit ProgramDeactivated(id);
    }

    /// @dev Stock-split style multiplier. (2,1) doubles every balance,
    ///      (1,2) halves every balance.
    function _applySplit(uint256 numerator, uint256 denominator) internal virtual {
        if (numerator == 0 || denominator == 0) revert BadSplit();
        _accrue();
        yieldIndex = yieldIndex * numerator / denominator;
        _checkpointIndex();
        emit SplitApplied(numerator, denominator, yieldIndex);
    }

    // ---------------------------------------------------------------
    // Conversions
    // ---------------------------------------------------------------

    /// @notice Convert APY in basis points (e.g. 500 = 5%) into a linear
    ///         per-second rate (RAY-scaled).
    function APYBpsToRate(uint256 apyBps) public pure returns (uint128) {
        return uint128((apyBps * RAY) / (10_000 * SECONDS_PER_YEAR));
    }

    // ---------------------------------------------------------------
    // Internal — share math
    // ---------------------------------------------------------------

    function _amountToShares(uint256 amount) internal view returns (uint256) {
        return amount * RAY / yieldIndex;
    }

    function _amountToSharesUp(uint256 amount) internal view returns (uint256) {
        uint256 num = amount * RAY;
        return (num + yieldIndex - 1) / yieldIndex;
    }

    function _transferShares(address from, address to, uint256 s) internal {
        if (to == address(0)) revert ZeroAddress();
        if (_shares[from] < s) revert InsufficientBalance();
        unchecked {
            _shares[from] -= s;
            _shares[to] += s;
        }
    }

    // ---------------------------------------------------------------
    // Internal — yield index calculation
    // ---------------------------------------------------------------

    /// @dev Splits [lastAccrualTime, now] at every program start/end
    ///      breakpoint, then in each sub-segment applies the SUM of all
    ///      active rates as linear yield. Composes multiplicatively across
    ///      sub-segments. O(programs²) worst case — keep program count
    ///      bounded.
    function _currentIndex() internal view returns (uint256) {
        uint256 idx = yieldIndex;
        uint64 from = lastAccrualTime;
        uint64 to = uint64(block.timestamp);
        if (from >= to) return idx;

        uint256 n = _programs.length;
        if (n == 0) return idx;

        uint64[] memory bps = new uint64[](2 * n + 2);
        uint256 bpCount;
        bps[bpCount++] = from;
        bps[bpCount++] = to;
        for (uint256 i; i < n; ++i) {
            YieldProgram memory p = _programs[i];
            uint64 e = p.end == 0 ? type(uint64).max : p.end;
            if (p.start > from && p.start < to) bps[bpCount++] = p.start;
            if (e > from && e < to)             bps[bpCount++] = e;
        }

        for (uint256 i = 1; i < bpCount; ++i) {
            uint64 v = bps[i];
            uint256 j = i;
            while (j > 0 && bps[j - 1] > v) {
                bps[j] = bps[j - 1];
                --j;
            }
            bps[j] = v;
        }

        for (uint256 k; k + 1 < bpCount; ++k) {
            uint64 segStart = bps[k];
            uint64 segEnd = bps[k + 1];
            if (segEnd == segStart) continue;

            uint256 sumRate;
            for (uint256 i; i < n; ++i) {
                YieldProgram memory p = _programs[i];
                uint64 e = p.end == 0 ? type(uint64).max : p.end;
                if (p.start <= segStart && e >= segEnd) {
                    sumRate += p.ratePerSecond;
                }
            }
            if (sumRate == 0) continue;

            uint256 dt = segEnd - segStart;
            idx += (idx * sumRate * dt) / RAY;
        }
        return idx;
    }

    function _accrue() internal {
        uint64 from = lastAccrualTime;
        uint64 to = uint64(block.timestamp);
        if (from == to) return;

        uint256 newIndex = _currentIndex();
        if (newIndex != yieldIndex) {
            yieldIndex = newIndex;
            _checkpointIndex();
            emit Accrued(newIndex, to - from);
        }
        lastAccrualTime = to;
    }

    function _checkpointIndex() internal {
        IndexPoint storage last = _indexHistory[_indexHistory.length - 1];
        if (last.timestamp == uint64(block.timestamp)) {
            last.index = uint192(yieldIndex);
        } else {
            _indexHistory.push(IndexPoint(uint64(block.timestamp), uint192(yieldIndex)));
        }
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Mainnet addresses on Gnosis Chain (chain id 100).
library GnosisAddresses {
    address internal constant BREAD = 0xa555d5344f6FB6c65da19e403Cb4c1eC4a1a5Ee3;
    address internal constant WXDAI = 0xe91D153E0b41518A2Ce8Dd3D7944Fa863463a97d;
    address internal constant X3CRV = 0x1337BedC9D22ecbe766dF105c9623922A27963EC;
    /// @dev Monerium EURe v2 (the token Gnosis Pay / Rebind cards spend).
    address internal constant EURE = 0x420CA0f9B9b604cE0fd9C18EF134C705e5Fa3430;
    address internal constant CURVE_3POOL = 0x7f90122BF0700F9E7e1F688fe926940E8839F353;
    /// @dev Curve "EURe-3Crv" crypto pool: coin 0 = EURe, coin 1 = x3CRV.
    address internal constant CURVE_EURE_POOL = 0x056C6C5e684CeC248635eD86033378Cc444459B0;
    /// @dev Curve stableswap-ng "BREAD / WXDAI" pool: coin 0 = BREAD, coin 1 = WXDAI.
    address internal constant CURVE_BREAD_POOL = 0xf3D8F3dE71657D342db60dd714c8a2aE37Eac6B4;
}

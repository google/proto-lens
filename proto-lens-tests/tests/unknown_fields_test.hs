{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
module Main (main) where

import qualified Data.ByteString as B
import Data.ByteString.Builder (Builder)
import qualified Data.ByteString.Builder as Builder
import Data.Either (isLeft)
import Data.List (isPrefixOf, isSuffixOf)
import Data.ProtoLens
import qualified Data.ProtoLens.Encoding.Wire as Wire
import qualified Data.Text.Lazy as LT
import Data.Word (Word64)
import Lens.Family2 ((&), (.~))
import Test.QuickCheck (arbitrary, choose, counterexample, forAll, (.&&.), (===))
import Test.Tasty (testGroup)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@=?))

import Data.ProtoLens.TestUtil
import Proto.UnknownFields
import Proto.UnknownFields_Fields

main :: IO ()
main = testMain
    [ testPreserveUnknownFields
    , testPreserveMismatchedFields
    , testUnknownGroup
    , testUnknownLengthyNesting
    ]


testPreserveUnknownFields :: TestTree
testPreserveUnknownFields =
    let sub = tagged 50 (VarInt 43) <> tagged 51 (Lengthy $ tagged 52 (Fixed32 44))
    in testUnknownSerialization
        "unknown fields"
        ((defMessage :: Raw)
            & a .~ 42
              & b .~ 17
              & unknownFields .~
                  [ TaggedValue 100 $ Wire.VarInt 101
                  , TaggedValue 150 $ Wire.Lengthy
                                    $ toStrictByteString sub
                  , TaggedValue 200 $ Wire.Lengthy "abcde"
                  -- Make sure we allow multiple values for the same tag
                  -- (in particular, to support unknown repeated fields):
                  , TaggedValue 100 $ Wire.VarInt 102
                  ])
        (vcat [ keyedInt "a" 42
              , keyedInt "b" 17
              , keyedInt "100" 101
              , braced "150" $ keyedInt "50" 43
                    $+$ braced "51" (keyedInt "52" 44)
              , keyedStr "200" "abcde"
              , keyedInt "100" 102
              ])
        (mconcat
              [ tagged 1 $ VarInt 42
              , tagged 2 $ Fixed32 17
              , tagged 100 $ VarInt 101
              , tagged 150 $ Lengthy sub
              , tagged 200 $ Lengthy "abcde"
              , tagged 100 $ VarInt 102
              ])

testPreserveMismatchedFields :: TestTree
testPreserveMismatchedFields =
    testUnknownSerialization
        "mismatched fields"
        ((defMessage :: Raw)
              & unknownFields .~
                  [ TaggedValue 1 $ Wire.Fixed32 42
                  , TaggedValue 2 $ Wire.Lengthy "abcde"
                  ])
        (vcat [ keyedInt "1" 42
              , keyedStr "2" "abcde"
              ])
        (mconcat
              [ tagged 1 $ Fixed32 42 -- expects a varint
              , tagged 2 $ Lengthy "abcde" -- expects a fixed32
              ])



-- TODO: The way that we display groups is somewhat hacky.
testUnknownGroup :: TestTree
testUnknownGroup =
    testUnknownSerialization "unknown group"
          ((defMessage :: Raw)
              & a .~ 42
              & b .~ 17
              & unknownFields .~
                  [ TaggedValue 100 Wire.StartGroup
                  , TaggedValue 150 $ Wire.VarInt 5
                  , TaggedValue 100 Wire.EndGroup
                  ])
          (vcat [ keyedInt "a" 42
                , keyedInt "b" 17
                , keyed "100" "start_group"
                , keyedInt "150" 5
                , keyed "100" "end_group"
                ])
          (mconcat
                [ tagged 1 $ VarInt 42
                , tagged 2 $ Fixed32 17
                , tagged 100 GroupStart
                , tagged 150 $ VarInt 5
                , tagged 100 GroupEnd
                ])

testUnknownSerialization
    :: forall msg . (Eq msg, Show msg, Message msg)
    => String -> msg -> Doc -> Builder -> TestTree
testUnknownSerialization name msg ts bs = testCase name $ do
    let bs' = toStrictByteString bs
    bs' @=? encodeMessage msg
    Right msg @=? decodeMessage bs'
    renderIndenting ts @=? renderIndenting (pprintMessage msg)
    -- Can't decode unknown fields from text format
    satisfies isLeft (readMessage $ LT.pack $ show ts :: Either String msg)

testUnknownLengthyNesting :: TestTree
testUnknownLengthyNesting = testGroup "unknown length-delimited field nesting limit"
    [ testProperty "depths 1..10 render as nested submessages" $
        forAll (choose (1, 10)) $ \depth ->
        forAll (choose (100, 1000 :: Word64)) $ \outerTag ->
        forAll arbitrary $ \(leafVal :: Word64) ->
            let leafBs = toStrictByteString (tagged 1 (VarInt leafVal))
                wire = buildNestedUnknownLengthy outerTag depth leafBs
                expectedDoc =
                    expectedNestedDoc (show outerTag) depth
                        (keyedInt "1" (fromIntegral leafVal))
            in case decodeMessage wire :: Either String Raw of
                Left err -> counterexample ("decodeMessage failed: " ++ err) False
                Right msg ->
                    renderIndenting (pprintMessage msg) === renderIndenting expectedDoc

    , testCase "sibling unknown fields do not share depth budget" $ do
        let child1 = buildNestedUnknownLengthy 2 9 leafVarInt
            child2 = buildNestedUnknownLengthy 3 9 leafVarInt
            wire = toStrictByteString $
                tagged 202 (Lengthy (Builder.byteString child1 <> Builder.byteString child2))
        msg <- decodeRaw wire
        let expectedDoc = braced "202" $
                expectedNestedDoc "2" 9 (keyedInt "1" 7)
                $+$ expectedNestedDoc "3" 9 (keyedInt "1" 7)
        renderIndenting expectedDoc @=? renderIndenting (pprintMessage msg)

    , testCase "depth 11 falls back to raw bytes past level 10" $ do
        let wire = buildNestedUnknownLengthy 200 11 leafVarInt
        msg <- decodeRaw wire
        -- Levels 1..10 parse as submessages; level 11's payload (0x08 0x07) is
        -- rendered as an escaped byte string.
        let expectedDoc = expectedNestedDoc "200" 10 (keyedStr "1" "\\010\\007")
        renderIndenting expectedDoc @=? renderIndenting (pprintMessage msg)

    , testProperty "depths above 10 cap nesting at 10 and fall back to bytes" $
        forAll (choose (11, 25)) $ \depth ->
        forAll (choose (100, 1000 :: Word64)) $ \outerTag ->
            let wire = buildNestedUnknownLengthy outerTag depth leafVarInt
                expectedPrefix = show outerTag ++ " { 1 { 1 { 1 { 1 { 1 { 1 { 1 { 1 { 1 { 1: \""
                expectedSuffix = "\" } } } } } } } } } }"
            in case decodeMessage wire :: Either String Raw of
                Left err -> counterexample ("decodeMessage failed: " ++ err) False
                Right msg ->
                    let out = showMessageShort msg
                    in counterexample ("output: " ++ out) $
                        (expectedPrefix `isPrefixOf` out)
                        .&&. (expectedSuffix `isSuffixOf` out)

    , testCase "deeply nested payload (depth 50000) renders with bounded output" $ do
        let wire = buildNestedUnknownLengthy 200 50000 leafVarInt
        msg <- decodeRaw wire
        let out = showMessage msg
            expectedPrefix = "200 { 1 { 1 { 1 { 1 { 1 { 1 { 1 { 1 { 1 { 1: \""
        assertBool ("unexpected prefix: " ++ take 80 (unwords (words out)))
            (expectedPrefix `isPrefixOf` unwords (words out))
        -- Raw byte escaping expands each byte by at most 4 chars (\NNN), so a
        -- ~194 KB payload must remain well under 1 MiB.
        assertBool ("output unexpectedly large: " ++ show (length out))
            (length out < 1000000)
    ]
  where
    -- Field 1, VarInt 7: 0x08 0x07.
    leafVarInt :: B.ByteString
    leafVarInt = toStrictByteString (tagged 1 (VarInt 7))

    decodeRaw :: B.ByteString -> IO Raw
    decodeRaw bs = case decodeMessage bs of
        Right msg -> return msg
        Left err -> assertFailure ("decodeMessage failed: " ++ err)

    -- Build a wire payload with @depth@ nested unknown Lengthy wrappers around
    -- @leafBs@ in O(depth) time and O(1) stack.  The outermost wrapper uses
    -- @outerTag@ and all inner wrappers use tag 1.  Requires @depth >= 1@.
    buildNestedUnknownLengthy :: Word64 -> Int -> B.ByteString -> B.ByteString
    buildNestedUnknownLengthy outerTag depth leafBs =
        toStrictByteString $
            tagged outerTag (Lengthy (foldMap Builder.byteString innerHeaders
                                          <> Builder.byteString leafBs))
      where
        innerHeaders = go (depth - 1) (B.length leafBs) []
        go 0 _ acc = acc
        go n !len acc =
            -- Tag 1, wire type 2 (Lengthy): (1 << 3) | 2 = 0x0A.
            let hdr = toStrictByteString (Builder.word8 0x0A <> varInt (fromIntegral len))
            in go (n - 1) (len + B.length hdr) (hdr : acc)

    -- Build the expected nested Doc for @outerTag@ wrapping @depth - 1@ levels
    -- of tag 1 around @innerDoc@.  Requires @depth >= 1@.
    expectedNestedDoc :: String -> Int -> Doc -> Doc
    expectedNestedDoc outerTag depth innerDoc =
        braced outerTag (go (depth - 1) innerDoc)
      where
        go 0 doc = doc
        go n doc = braced "1" (go (n - 1) doc)
